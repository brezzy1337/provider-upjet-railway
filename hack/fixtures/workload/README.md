# workload fixtures

Harness fixtures for `hack/native-cluster.sh verify` (Phase 3, item 3: the `Workload` API with
presets; item 4: `spec.publish.railway`). Like `hack/fixtures/kubernetescluster/`, this directory
holds no XRD: the XRD `workloads.platform.railway.crossplane.io` and its Composition
`workload-presets` are the product API under `cluster/compositions/workload/`, which the supervisor
applies at boot. Nothing in `cluster/images/control-plane/` reads this directory, and nothing here
belongs on a plane that users apply Workloads to (see the `local` ProviderConfig below).

| File                               | What it is |
|------------------------------------|------------|
| `providerconfig-local.yaml`        | Two namespaced `ProviderConfig`s named `local` in `workload-probe`, `kubernetes.m.crossplane.io/v1alpha1` and `helm.m.crossplane.io/v1beta1`, `credentials.source: Secret` -> `local-kubeconfig`/`kubeconfig` in the same namespace. |
| `secret-hermes-env.yaml`           | Secret `hermes-probe-env` in `workload-probe` with two **fake** keys (`API_SERVER_KEY`, `ANTHROPIC_API_KEY`); the hermes preset copies it. |
| `workload-manifests.yaml`          | `Workload` `probe-manifests`, `preset: manifests`, `targetNamespace: workload-target`, one `v1 ConfigMap` `probe-cm` whose `metadata.namespace` is deliberately wrong. |
| `workload-manifests-denied.yaml`   | Negative: `manifests.items` with a `v1 Namespace` and no `allowClusterScoped: true`. Dry-run only; the XRD's CEL rule must refuse it. |
| `probe-dashboard-pod.yaml`         | One bare `v1 Pod` `probe-dashboard-pod` (image `registry.invalid/none:0`, a security context that passes Pod Security `restricted`), applied into `workload-target` right before the admin dashboard runs (step 8). Nothing runs it: the plane has no scheduler, so it stays `Pending`. |
| `workload-manifests-hostpath.yaml` | Negative: `Workload` `probe-hostpath` with a `v1 Pod` mounting a `hostPath` volume. Applied for real; the template must `fail` and apply nothing. |
| `workload-hermes.yaml`             | `Workload` `probe-hermes`, `preset: hermes`, `targetNamespace: workload-hermes`, `secretRef hermes-probe-env`, `host hermes.probe.invalid`, `resources.cpu 500m` and `resources.cpuLimit 1500m` (no `memory`, so the XRD's default). |
| `workload-hermes-bundle.yaml`      | `Workload` `probe-hermes-bundle`, `preset: hermes`, `targetNamespace: workload-hermes-bundle`, `secretRef hermes-probe-env`, `contextBundle.url https://bundle.probe.invalid/api/deploy/hermes-context-bundle` (a **fake** URL; the block's one field), no `host`, no `resources` (so the case without `cpuLimit`). |
| `workload-hermes-access.yaml`      | `Workload` `probe-access`, `preset: hermes`, `targetNamespace: workload-access`, `secretRef hermes-probe-env`, no `hermes.host`, and `spec.access`: `host agent.example.com`, `oidc.issuer https://issuer.example.com`, `oidc.clientId agent-1`, `oidc.scopes [openid, offline_access]`, `oidc.requiredClaims {agent_owner: soul-1}`, `session.refreshInterval 1m`, `publicPaths [/healthz, /hooks/ping, /v1.0/ping]` (exact paths), no `tlsSecretName`. Example names only; nothing in the block is a secret. |
| `workload-hermes-access-min.yaml`  | `Workload` `probe-access-min`, `preset: hermes`, `targetNamespace: workload-access-min`, `secretRef hermes-probe-env`, and the smallest `spec.access`: `host agent-min.example.com`, `oidc.issuer https://issuer.example.com`, `oidc.clientId agent-min`, `oidc.allowAnyAccount true` (a block must say who is let in). Everything else is a default, from the schema or, for `port` and `proxyImage`, from the Composition. |
| `context-bundle-stub.py`           | Not a manifest: the local HTTPS stub of a context bundle that `verify` starts with `python3` on `127.0.0.1:18099` to run the `context-bundle` init container's script against (Python 3 standard library; its header says how it answers and what it logs). |
| `context-identity-check.py`        | Not a manifest: checks a ServiceAccount token as a bundle's server would (signature, issuer, audience, subject, lifetime) against what `hack/cluster-identity-keys.sh` printed, and prints a verdict, never the token. `verify` runs it with `python3` on tokens it mints on the plane (Python 3 standard library). |
| `secret-openclaw-env.yaml`         | Secret `openclaw-probe-env` in `workload-probe` with two **fake** keys (`OPENCLAW_GATEWAY_TOKEN`, `ANTHROPIC_API_KEY`); the openclaw preset copies it. |
| `workload-openclaw.yaml`           | `Workload` `probe-openclaw`, `preset: openclaw`, `targetNamespace: workload-openclaw`, `secretRef openclaw-probe-env`, `host openclaw.probe.invalid`, `tlsSecretName probe-tls`, `trustedProxies [10.244.0.0/16]` (an example range that stands for the target cluster's pod range), no `image` (so the XRD's default). |
| `workload-openclaw-min.yaml`       | `Workload` `probe-openclaw-min`, `preset: openclaw`, `targetNamespace: workload-openclaw-min`, `secretRef openclaw-probe-env`, no `host` (so no Ingress) and no `trustedProxies`, `resources.memory 768Mi`, no `image`. |
| `workload-publish.yaml`            | `Workload` `probe-publish`, `preset: hermes`, `targetNamespace: workload-publish`, `host hermes.probe.invalid`, `tlsSecretName probe-tls`, `spec.publish.railway.targetRef.name probe-website`, no `variableName` (so `PROBE_PUBLISH_ENDPOINT`). |
| `railwaypublishtarget.yaml`        | `RailwayPublishTarget` `probe-website` (cluster-scoped): **fake UUID** `serviceId` and `environmentId`, `variableNames [PROBE_PUBLISH_ENDPOINT]`, `allowedNamespaces [workload-probe]`. |
| `railwaypublishtarget-closed.yaml` | `RailwayPublishTarget` `probe-closed`: the same IDs and variable, `allowedNamespaces [workload-probe-elsewhere]` (a namespace that does not exist), for the "namespace not listed" refusal. |
| `workload-helm.yaml`               | `Workload` `probe-helm`, `preset: helm`, `targetNamespace: workload-helm`, chart `ingress-nginx` `4.13.0` from `https://kubernetes.github.io/ingress-nginx`, `controller.replicaCount 1`, `controller.admissionWebhooks.enabled false`. |

Every XR carries `clusterRef.name: local` and selects the Composition through the XRD's
`defaultCompositionRef` (`workload-presets`).

## The `local` ProviderConfig: pointing the providers at the plane itself

A `Workload`'s composed `Object`s (provider-kubernetes) and `Release`s (provider-helm) reference
`providerConfigRef: {kind: ProviderConfig, name: <spec.clusterRef.name>}` in the XR's namespace.
On the nodeless plane both providers can target the plane's **own** API server: with `local`
resolving to the plane's internal kubeconfig, a `Workload` with `clusterRef.name: local` has its
Objects applied onto the plane, which proves the whole chain (XRD, Composition, functions,
provider-kubernetes, provider-helm wiring) without any cloud. Nothing leaves the API server for
the `manifests`, `hermes` and `openclaw` presets.

Why `source: Secret` and not `InjectedIdentity`: in provider-kubernetes v1.4.1
(`pkg/kube/client/client.go`, `resolve`) `InjectedIdentity` is `rest.InClusterConfig()`, which
needs `KUBERNETES_SERVICE_HOST` and the service-account files under
`/var/run/secrets/kubernetes.io/serviceaccount`; a supervised process has neither, and provider-helm
v1.5.0 builds its clients with the same package. `verify` therefore creates the Secret
`local-kubeconfig` in `workload-probe` from the plane's internal kubeconfig file (`.work/native/home/kubeconfig`,
the one `verify` itself uses, certificates inline) with
`kubectl create secret generic local-kubeconfig --from-file=kubeconfig=<path> --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -`,
the same idiom the supervisor uses for the provider credential Secrets: the credential travels by
file path, never on a command line, and no `last-applied-configuration` copy is kept. It is
encrypted at rest like every Secret on the plane (B3) and goes with the namespace at the end of the
probe.

**Harness only.** That Secret is the plane's admin identity: whoever can create a `Workload` in
`workload-probe` while it exists writes arbitrary objects into the plane as admin. Never apply
`providerconfig-local.yaml` to a plane users reach, and never create such a Secret there.

## Fake values

`secret-hermes-env.yaml` holds `API_SERVER_KEY: fake-api-server-key-for-harness` and
`ANTHROPIC_API_KEY: fake-anthropic-key-for-harness`. They authenticate nothing: no Pod ever runs on
the plane, so nothing reads them. `verify` compares the **key lists** of the source and copied
Secrets (a go-template over `.data` that prints key names). For `probe-hermes-bundle` it also reads
the two values from the fixture with `sed` (`workload_context_env_values`) and requires that they,
plain or base64, are in the spec of the one Object that copies them and in no other composed
Object's, nor in that Object's status or its stored bytes (compared with shell builtins and
`grep` patterns from a file descriptor, `base64` fed on stdin). Even these fake values are never an
argument of a process and never printed. Do not replace them with real keys.

No fixture holds a token of the context bundle: `spec.hermes.contextBundle` takes no Secret. The
tokens of the stub runs are literals in `hack/native-cluster.sh` (`workload_context_bundle_runs`),
written by builtins into files of the scratch directory: the one the stub expects,
`fake-header.fake-context-bundle-token-for-harness.fake-signature`, which has the three-part shape
of a JWT and is none; `probe-wrong-token`; one with a line break inside, which starts with
`probe-broken-token`; and one of 18000 bytes, `probe-large-token.` repeated. The script is told a
file's path, as in the pod.

The tokens of the identity checks are **not** fake: the plane's API server signs them. They name a
ServiceAccount without any RoleBinding, for audiences that do not exist
(`https://bundle.probe.invalid`, `https://other.probe.invalid`), and live 600 s. They go from
`kubectl create token` into files of the scratch directory (mode 700), are removed right after the
checks, and are never printed and never an argument of a process.

The bundle's URL is the plain field `spec.hermes.contextBundle.url` of
`workload-hermes-bundle.yaml`, `https://bundle.probe.invalid/api/deploy/hermes-context-bundle`
(the reserved `.invalid` TLD, so nothing resolves it, and nothing on the plane requests it). It is
not a secret; `verify` reads it from the fixture with `sed`, prints it in check titles,
compares the init container's environment with it, derives its origin
(`https://bundle.probe.invalid`), which the projected token's audience must equal, and takes its path
(`/api/deploy/hermes-context-bundle`) as the path its local stub serves the bundle under.

The two `spec.access` fixtures hold no secret and no fake one: a host, an issuer URL, a client id
(a public client, so there is no client secret), scopes, and one claim with its value or
`allowAnyAccount: true`. The hosts are under `example.com`, which is reserved: no issuer answers
at `https://issuer.example.com`, and nothing on the plane asks it, since no proxy runs. The
session token and the cookie secret of a pod are generated by the `access-secrets` init container
at each start; the runs `verify` makes of its script on the host write such values into a scratch
directory under `.work/native` (mode 700, removed on every way out). The runs of the other init
container's script, `access-setup`, are made in the same directory, with stand-ins for the
image's `hermes` program and example file, which `verify` writes there and which hold and
receive no secret; that script is given no directory of the secrets. The generated values open
nothing, as no Webapp and no proxy runs, and they are still never printed and never an argument
of a process: `verify` compares their lengths, their alphabet and the relation between the token
and the `bearer` file with shell builtins, and searches the output of both scripts for them with
`grep -F -f` and a pattern file.

`secret-openclaw-env.yaml` holds `OPENCLAW_GATEWAY_TOKEN: fake-gateway-token-for-harness` and
`ANTHROPIC_API_KEY: fake-anthropic-key-for-harness`, fake in the same way and compared the same
way (key names only). No Gateway runs, so the token opens nothing.

`railwaypublishtarget.yaml` and `railwaypublishtarget-closed.yaml` hold
`serviceId: 00000000-0000-4000-8000-000000000001` and
`environmentId: 00000000-0000-4000-8000-000000000002`. They are **fake UUIDs**, shape-valid so the
CRD's UUID pattern admits them, and they name no Railway service. The `Workload` fixture carries no
Railway ID at all. The composed `Variable` is reconciled against the **real** Railway API with the
plane's `RAILWAY_TOKEN`, which is why the round trip runs only on a plane that holds the documented
fake token (see "The fake-token gate" below). Do not point these fixtures at a real service or
environment.

## Derived cases

`verify` builds its negative and follow-up cases from the admitted fixtures with `sed`, so a
fixture and its variants cannot drift apart. The headers of `workload-publish.yaml`,
`railwaypublishtarget.yaml`, `workload-manifests.yaml`, `workload-openclaw.yaml` and
`workload-openclaw-min.yaml` say which lines the expressions rely on (the metadata `name` line,
`targetNamespace`, `host`, `tlsSecretName`, the one-line `targetRef: {name: ...}`, the publish
block last in the file, `variableNames` on one line; for openclaw the `preset` line, the
`openclaw:` line with its block last in the file, `host`, `tlsSecretName` and `trustedProxies`
with its list on that one line; for the minimal openclaw fixture the `openclaw:` line; for
`workload-hermes-bundle.yaml` the `contextBundle:` line, indented by four spaces, and its `url` on
the next, indented by six spaces and unquoted, with a path, and `name` and `targetNamespace`,
indented by two). From that fixture come these cases: a `secretRef` line added to the block after
the `url`; the block emptied (`contextBundle: {}`, the `url` line turned into a comment); the `url`
replaced, by `"http://bundle.probe.invalid/x"`, `"https://bundle.probe.invalid/x?a=1"`,
`"https://u:p@bundle.probe.invalid/x"`, six URLs whose host is no public DNS name and one with a
port (step 3 lists them); `targetNamespace: kube-system`, with the block and with its two lines
deleted; and the name `default`. The header of `workload-hermes-access.yaml` lists its lines
(`name` and `targetNamespace`; the `secretRef`'s `name`; the `access:` line with its block last in
the file; the file's only `    host: ` line; `issuer`, `clientId`, the one-line `scopes`, the
`requiredClaims:` line and the one claim under it; `refreshInterval`, with no `maxLifetime`; the
one-line `publicPaths`). From it come the admission cases of step 3, "The sign-in proxy" (the
first of them is `workload-manifests.yaml` with an access block appended after its last line;
the case without a claim turns the `requiredClaims:` line into a comment and deletes the claim's
line, and the case with both adds `allowAnyAccount: true` after the claim's line), the Workload
`probe-access-claim` (renamed, with `targetNamespace: workload-access-claim` and the claim named
`agent.owner`) and the removal of the block (everything from the `access:` line on deleted). From
`workload-hermes-access-min.yaml` comes one update: `tlsSecretName: probe-tls` added after the
`host` line and a `contextBundle` with the bundle fixture's URL added after the `secretRef`'s
`name`. A case that cannot be derived because a layout changed is a FAIL that says so, never a
silent pass. The openclaw cases that take a line away to show a rule replace it with a comment
line instead of deleting it, so the derivation can be checked on the result.
After a FAIL of a derived case `verify` repeats the dry run and prints the API server's answer on
one line, so the output says whether the case was admitted or refused for another reason.

## What `verify` does with it (`workload_probe`)

Setup (a failure at any step ends the probe instead of cascading):

1. Waits for the XRD `workloads.platform.railway.crossplane.io` to be `Established` and for the
   CompositionRevision of `workload-presets` to report `ValidPipeline=True`. Then waits up to 60 s
   for the generated CRD of the same name to list, for `v1alpha1`, exactly the printer columns
   `PRESET CLUSTER ENDPOINT TARGET-NAMESPACE OBJECTS PUBLISH ACCESS` (declared by the XRD; `ACCESS`
   is priority 1, so it shows with `-o wide` only) followed by
   `SYNCED READY COMPOSITION COMPOSITIONREVISION AGE` (the five Crossplane appends;
   `COMPOSITIONREVISION` is priority 1, so it shows with `-o wide` only), in that order. A mismatch
   is one FAIL and does not end the probe; the `kubectl get` table check of the manifests preset
   (check 1 below) is then not run (no SKIP line, nothing counted: the CRD FAIL already reports
   the cause). The exact list is tied to the Crossplane pin (`CROSSPLANE_VERSION` in the
   `Makefile`).
2. Creates `workload-probe`, builds `local-kubeconfig` as above, applies `providerconfig-local.yaml`
   `secret-hermes-env.yaml` and `secret-openclaw-env.yaml`.
3. Removes leftovers of an interrupted run: the thirteen XRs (`probe-manifests`, `probe-hermes`,
   `probe-hermes-bundle`, `default`, `probe-access`, `probe-access-min`, `probe-access-claim`,
   `probe-openclaw`, `probe-openclaw-min`, `probe-helm`,
   `probe-hostpath`, `probe-publish`, `probe-publish-second`), their composed Objects, Releases,
   publish Secret and Variable (found by the label `crossplane.io/composite`; finalizers stripped
   after 60 s if any remain) and the thirteen target namespaces `workload-target`, `workload-hermes`,
   `workload-hermes-bundle`, `workload-hermes-default`, `workload-access`, `workload-access-min`,
   `workload-access-claim`, `workload-openclaw`,
   `workload-openclaw-min`, `workload-helm`, `workload-hostpath`, `workload-publish`,
   `workload-publish-second` (deleted by hand here, and `workload-hermes-default` also in step 3,
   if its case had to create it), waiting up to 120 s for all of it to be gone; then the
   cluster-scoped targets `probe-website` and `probe-closed`.

Checks, in order (composed resources are found by the label `crossplane.io/composite=<xr>` and
told apart by the **annotation** `crossplane.io/composition-resource-name`, which Crossplane sets
from the function's `gotemplating.fn.crossplane.io/composition-resource-name`):

1. **manifests preset.** Applies `workload-manifests.yaml`; waits (120 s each) for Objects
   `namespace` and `manifest-0`; for `kubectl -n workload-target get configmap probe-cm` to show
   `data.hello: world` (so the Composition overwrote `should-be-overwritten`); for the XR to be
   `Ready=True`; and for `status.targetNamespace workload-target`, `status.providerConfig local`
   and `status.objects 2` (an integer: the namespace plus one per item); then, only when the
   CRD column-list check of setup step 1 passed, `kubectl get` on the XR (default output) must
   print a table whose header starts `NAME PRESET CLUSTER ENDPOINT` and whose row starts
   `probe-manifests manifests local` (compared no further: `ENDPOINT` is empty for this preset).
2. **Guardrails.** `kubectl apply --dry-run=server` of `workload-manifests-denied.yaml` must fail
   with a message containing `allowClusterScoped`; the same dry run of `workload-manifests.yaml`
   with a `hermes: {secretRef: {name: x}}` block inserted (by `sed`, after the `preset: manifests`
   line) must fail with a message that mentions `preset` or `hermes`; `workload-manifests-hostpath.yaml`
   is applied for real, a condition message of the XR must mention `hostPath` within 120 s, and no
   composed Object other than (at most) `namespace` may exist. The XR is then deleted. The
   template's `fail` is only an early error for the one pattern it can see; what the plane
   enforces is Pod Security Admission at `baseline` on every target namespace (next step), which
   refuses a `hostPath` volume, privileged containers and the rest of the baseline list on the
   target cluster whatever the item looks like.
3. **hermes preset.** Applies `workload-hermes.yaml`; waits for Objects `namespace`, `secret`,
   `pvc`, `deployment`, `service`, `ingress`; for `deployment/probe-hermes`, `service/probe-hermes`,
   `persistentvolumeclaim/probe-hermes-data` and `ingress/probe-hermes` in `workload-hermes` with
   the container `hermes` at image `nousresearch/hermes-agent:v0.23.4`, args `gateway run`, an env
   var `API_SERVER_ENABLED` and a mount at `/opt/data`; for the namespace `workload-hermes` to
   carry the label `pod-security.kubernetes.io/enforce=baseline` (written by the Composition); for
   the Deployment's Pod template to have `automountServiceAccountToken: false` and the `hermes`
   container `securityContext.allowPrivilegeEscalation: false`; for that container's
   `securityContext.capabilities` to be `drop: [ALL]` and `add: [CHOWN, SETUID, SETGID,
   DAC_OVERRIDE, FOWNER]`, in that order (the image starts as root and drops to uid 10000; with
   `drop: [ALL]` alone it crash-looped on the live cluster of 2026-12-05); for that container's
   `resources` to be requests `500m`/`4Gi` and limits `1500m`/`4Gi` (the fixture's `resources.cpu`
   as the CPU request and its `resources.cpuLimit` as the CPU limit, beside the default memory;
   `probe-hermes-bundle` below is the Workload without a `cpuLimit`); for the key list of
   `workload-hermes/probe-hermes-env` to equal that of `workload-probe/hermes-probe-env`; for the
   `deployment` Object to be `Synced=True` and `Ready=False` (its readiness follows the
   Deployment's `Available` condition, which cannot be `True` without nodes); and for
   `status.endpoint` to be `http://hermes.probe.invalid` (the fixture sets `host` and no
   `tlsSecretName`, so the Ingress serves plain HTTP and the endpoint says so).

   **With a context bundle** (`workload_context_bundle_probe`). `probe-hermes` stays as it is and
   a second Workload, `probe-hermes-bundle`, sets `spec.hermes.contextBundle` (its one field,
   `url`). The init container that fetches the bundle authenticates with the pod's own identity, a
   projected ServiceAccount token. The part prints:

   - 63 check lines and one SKIP line (the opt-in deadline run) by default;
   - 64 check lines and no SKIP line with `VERIFY_SLOW_CONTEXT_BUNDLE=1`;
   - 32 check lines and one SKIP line when `python3` or `openssl` is not installed on the host,
     with or without the opt-in (no token is checked and the script is not run at all then);
   - in each case one check line fewer and one SKIP line more when the supervisor starts no
     dashboard.

   Before the first line `verify` reads the fixture's `url` with `sed`; a fixture without exactly
   one such `https://` line, or with a `url` that has no path, is one FAIL that ends this part.

   Admission, 9 lines, all from `workload-hermes-bundle.yaml` with one thing changed, as
   server-side dry runs of a create (no such XR exists yet). Five lines of one case each: with a
   `secretRef: {name: hermes-probe-env}` in the block, refused with `unknown field
   "spec.hermes.contextBundle.secretRef"` (kubectl asks for strict field validation by default; for
   a client that does not, the API server drops the field); with the block empty; with
   `url: "http://bundle.probe.invalid/x"`; with `url: "https://bundle.probe.invalid/x?a=1"` (a
   query string); and with `url: "https://u:p@bundle.probe.invalid/x"` (user info). The last four
   must be refused with an answer that names `spec.hermes.contextBundle.url` (the field is required
   and has a pattern). Then four lines on what the pod's token may say:
   - The URL's origin becomes the token's audience, so a host that is no public DNS name is
     refused: `https://` followed by `kubernetes.default.svc.cluster.local`,
     `kubernetes.default.svc`, `kubernetes.default.svc:443`, `kubernetes.default`, `localhost` and
     `10.0.0.1`, each with the path `/x` and each with an answer that contains `must be a public DNS
     name`. The first one that is not refused so is named on stderr.
   - `https://bundle.example.com:8443/x` (a port) and the fixture's own `url` are accepted.
   - `targetNamespace: kube-system` is refused with `targetNamespace must not be a system
     namespace`, and accepted when the `contextBundle` is taken out.
   - A Workload named `default` is refused with `must not be named default`. The line ends with
     which layer did it. Normally that is admission (a dry run). If the dry run is admitted, the
     Workload is created with `targetNamespace: workload-hermes-default`, must report the text in a
     condition or an event within 120 s and compose no `serviceaccount` Object, and is then deleted
     and must be gone.

   Rendering, 23 lines. The fixture applies; its Objects must be exactly `namespace`, `secret`,
   `serviceaccount`, `pvc`, `deployment`, `service` (no `host`, so no `ingress`). The Object
   `probe-hermes-bundle-serviceaccount` must carry a `v1 ServiceAccount` `probe-hermes-bundle` for
   `workload-hermes-bundle` with `automountServiceAccountToken: false`, no `patchesFrom` and one
   `dependsOn`, on `probe-hermes-bundle-namespace`; and that ServiceAccount must exist there with
   the same `automountServiceAccountToken` and no `secrets` or `imagePullSecrets`.
   The key list of `probe-hermes-bundle-env` must equal that of `hermes-probe-env` and hold no
   `HERMES_CONTEXT_BUNDLE` key. The Deployment's Object must list
   `probe-hermes-bundle-serviceaccount` among its `dependsOn` references. The Deployment must have
   exactly one init container, `context-bundle`, at `nousresearch/hermes-agent:v0.23.4` like its
   only container `hermes`, with command `/usr/bin/python3 -I -c <script>` (the first three
   elements are compared; the script is `command[3]`). Its `env` must be exactly, in this order and all plain
   values, `HERMES_HOME=/opt/data`, `HERMES_CONTEXT_BUNDLE_URL` with the fixture's `url`,
   `HERMES_CONTEXT_BUNDLE_IDENTITY_FILE=/var/run/secrets/context-bundle/token` and
   `HERMES_CONTEXT_BUNDLE_STATE_DIR=/var/run/context-bundle-state`; and it must have no
   `envFrom`. The pod must have `serviceAccountName: probe-hermes-bundle` and
   `automountServiceAccountToken: false`. The `sources` of its volume `context-identity` must be
   exactly one `serviceAccountToken` with `path: token`, `audience: https://bundle.probe.invalid`
   (the origin `verify` derives from the fixture's `url`) and `expirationSeconds: 600`. The pod's
   volumes must be exactly `data`, `context-identity` and `context-state`, the last an
   `emptyDir: {}`. The init container must mount exactly `data` at `/opt/data`,
   `context-identity` at `/var/run/secrets/context-bundle`, `readOnly: true`, and `context-state`
   at `/var/run/context-bundle-state` (not read-only), and the `hermes` container `data` alone,
   so neither of the other two.

   No Secret may hold a bundle token: the one Object of `probe-hermes-bundle` that carries a
   Secret is `probe-hermes-bundle-secret`, the XR composed no Secret in `workload-probe`,
   `workload-hermes-bundle` holds the Secret `probe-hermes-bundle-env` and no other, and no Secret
   in either namespace has a `HERMES_CONTEXT_BUNDLE` key (key names only).

   Five lines are on the one Secret that is still copied, the env Secret. provider-kubernetes
   writes what it copies by `patchesFrom` into the Object's own `spec.forProvider.manifest.data` on
   the plane, base64. So, of the Objects composed from `probe-hermes-bundle`, each read on its own,
   the spec of `probe-hermes-bundle-secret` must hold the base64 form of both values of
   `secret-hermes-env.yaml`, no other Object's spec may hold one plain or base64, no spec may hold
   a plain form, and the Deployment's Object must name `probe-hermes-bundle-env` (so its manifest
   was read). What protects that one Object: the value of its etcd key
   `/registry/kubernetes.m.crossplane.io/objects/workload-probe/probe-hermes-bundle-secret`
   must start with `k8s:enc:secretbox:v1:` and hold neither form of either value (encrypted at rest
   with every other resource type); its `status.atProvider.manifest` must be there, of kind
   `Secret`, and hold neither form (provider-kubernetes runs with `--sanitize-secrets`); and
   `kubectl auth can-i` must answer `no` to `get` and to `list` of
   `objects.kubernetes.m.crossplane.io` in `workload-probe` for the applier
   (`kubeconfig-applier`) and for the dashboard's read-only identity (`kubeconfig-dashboard`; one
   SKIP line when the supervisor starts no dashboard). Until 2026-12-17 these lines were about the
   bundle's token, which had a Secret and an Object of its own.

   On the init container, `allowPrivilegeEscalation: false`,
   `capabilities.drop: [ALL]`, `capabilities.add: [CHOWN, DAC_OVERRIDE]` and seccomp
   `RuntimeDefault`; requests `50m`/`64Mi`, limits `250m`/`128Mi`. The `hermes` container must
   have requests `2`/`4Gi` and limits `2`/`4Gi`: the fixture sets no `resources`, so there is no
   `cpuLimit` and the CPU limit equals `cpu`, the XRD's default. The `hermes` container's
   `envFrom` must name `probe-hermes-bundle-env` alone, and nothing in that container, read whole,
   may mention `context-identity`, `/var/run/secrets`, `context-state`,
   `/var/run/context-bundle-state` or `HERMES_CONTEXT_BUNDLE`. `status.objects`
   must be `6` and `status.targetNamespace` `workload-hermes-bundle`. Last, `probe-hermes` (no
   `contextBundle`) must have none of it: no `initContainers`, no `serviceAccountName` and no
   volume but `data` in its Deployment (so no `context-state` either), no Object
   `probe-hermes-serviceaccount`, no ServiceAccount `probe-hermes`, and its six Objects as before.

   The identity, 4 lines. The plane is the target cluster of `ProviderConfig` `local`, so its own
   API server can sign a token for the composed ServiceAccount, and `verify` checks it the way a
   bundle's server would:
   1. `hack/cluster-identity-keys.sh`, with a stand-in for kubectl that prints canned documents,
      must exit 1 with nothing on stdout for an RSA key with its private member `d`, a symmetric
      key, an empty key list and a key set that cannot be read, without printing the made-up
      private value; the same RSA key without `d` must pass.
   2. The same script with the plane's kubeconfig must print the plane's issuer and at least one
      key, public members only. After a FAIL lines 3 and 4 are not run (no SKIP line, nothing
      counted).
   3. A token from `kubectl create token probe-hermes-bundle -n workload-hermes-bundle --audience
      https://bundle.probe.invalid --duration 600s` must verify against that output
      (`context-identity-check.py`): an RS256 signature by the key its header names, that issuer,
      `aud` exactly that origin, `sub`
      `system:serviceaccount:workload-hermes-bundle:probe-hermes-bundle`, `exp` 600 s after `iat`,
      and valid now.
   4. The same check must refuse a token of that ServiceAccount minted for
      `https://other.probe.invalid`, for its audience (so after its signature passed), and the
      token of line 3 carrying the other one's signature, for its signature.

   The script, 27 lines and one SKIP line (28 lines with `VERIFY_SLOW_CONTEXT_BUNDLE=1`).
   `verify` writes `command[3]` of the init container, as the API server
   stored it, to `context-bundle.py` in a scratch directory `.work/native/context-bundle.XXXXXX`
   (the file must end in `sys.exit(main())`), makes a self-signed certificate there with `openssl
   req -x509 ... -addext subjectAltName=IP:127.0.0.1` (two days, RSA 2048), starts
   `context-bundle-stub.py` on `127.0.0.1:18099` (`VERIFY_CONTEXT_BUNDLE_PORT` moves it) and runs
   the script twenty-two times (twenty-three with the opt-in) with the host's `python3`, started
   as the init container starts it, `python3 -I -c` with the script as the argument, with
   `HERMES_CONTEXT_BUNDLE_IDENTITY_FILE` at a token file (below, "wrong token" and the like are
   what that file holds), `SSL_CERT_FILE`
   pointing at that certificate (TLS verification stays on), `HERMES_HOME` at a directory of the
   scratch area and the URL `https://127.0.0.1:18099/api/deploy/hermes-context-bundle`: the
   fixture's path on the stub's address. `HERMES_CONTEXT_BUNDLE_STATE_DIR` is set in three runs
   only (lines 24 to 26), to one directory of the scratch area, and is unset in all the others,
   so in those the script has nowhere to remember a refusal. All of that happens in one subshell
   whose exit trap stops the stub by the pid it was started with, on every way out; the stub also
   ends by itself when that shell is gone, and after ten minutes at the latest. The subshell takes
   `RAILWAY_TOKEN`, `DIGITALOCEAN_TOKEN`, `CONTROL_PLANE_ENCRYPTION_KEY`,
   `CONTROL_PLANE_DASHBOARD_PASSWORD` and the proxy variables out of the environment first. The
   stub logs each request as `GET <path> auth=<ok|bad|none> <status>`, never a header value, and
   each run's output, exit status and request log are kept in the scratch directory and judged
   after the stub is gone. The directory is removed at the end, and by an exit trap when `verify`
   is interrupted or aborts (not when it is killed with `KILL`).

   The marker the script writes after a fetch, `<HERMES_HOME>/context/.bundle-fetched`, has
   exactly two lines (98 bytes, mode 644): a UTC timestamp as `%Y-%m-%dT%H:%M:%SZ`, then
   `url-sha256: ` and the sha256, 64 lower-case hex, of the bundle URL (stripped, without a
   trailing slash). After a failed run the marker decides: none is a first boot with nothing to
   keep (exit 1); one that records the current URL's digest keeps the files (exit 0); anything
   else (another digest, no such line, a marker or a `context` that is a symbolic link) is
   `fetch failed and the files on the volume are from another bundle URL; nothing is kept`
   (exit 1). Nothing is deleted in any case. `verify` computes the digest itself
   (`printf '%s' <url> | sha256sum`) wherever it asserts a marker. One failure is not the
   marker's to decide: an HTTP 403 for a file is the server's refusal (the agent is switched
   off). The script does not try that file again, asks for no later one, and exits 1 with
   `refused by the server (HTTP 403); the agent is not started and the files on the volume are
   left as they are`, whatever the marker records and without changing anything on the volume.
   With a directory in `HERMES_CONTEXT_BUNDLE_STATE_DIR` (in the pod the `emptyDir`
   `context-state`, which outlives a restart of the init container) it also leaves an empty file
   `refused-by-server` there. While that file exists, a run that fails for any other reason
   exits 1 with `refused earlier in this pod (HTTP 403) and this fetch failed; the agent is not
   started and the files on the volume are left as they are`, before the marker is looked at; a
   run in which all four files answer 200 removes the file.

   The lines:
   1. The script is read out of the Deployment (the init container is `context-bundle`, its
      command starts `/usr/bin/python3 -I -c`). A failure ends the step.
   2. The script's `FILES` tuple names exactly `SOUL.md`, `soul.md`, `system_prompt.md` and
      `doctrine.md`, in that order: the harness's own list, which the lines below are written
      against, so the two cannot drift.
   3. The stub starts, the runs are made and the stub is still alive after the last. After a
      FAIL the reason goes to stderr (no certificate, the port taken, the stub gone) and the
      lines after this one are not run (no SKIP line, nothing counted).
   4. The stub's pid is gone.
   5. **First boot** (the stub serves the label `bundle-one`, an empty home): exit 0, last line
      `context-bundle: fetched and wrote 4 files`, four `HTTP 200, <n> bytes (attempt 1 of 3)`
      lines; `SOUL.md`, `context/soul.md`, `context/system_prompt.md` and `context/doctrine.md`
      hold `bundle-one <file>`, the marker has the two lines above with the digest of the URL
      the run used, all five have mode 644 and nothing else is under the home (so no
      `.bundle-tmp` file); the stub saw exactly the four paths, in that order, each `auth=ok`.
      Read off a `cp -Rp` copy made right after the run, since a later run writes the same home
      again.
   6. **One file answering 404 on an empty home** (`system_prompt.md`): exit 1, last line
      `context-bundle: first fetch failed and there is nothing to keep`, the lines
      `system_prompt.md: failed: HTTP 404 (3 attempts)` and `doctrine.md: not fetched (an earlier
      file failed)`, an empty home, and a request log of `SOUL.md` and `soul.md` once and
      `system_prompt.md` three times, with no request for `doctrine.md`.
   7. **Wrong token on the home of line 5** (the same URL; the stub answers 404 and would serve
      `bundle-two` to the right token): exit 0, last line `context-bundle: fetch failed; the files
      already on the volume are kept`, the home byte for byte what line 5 left (`diff -r` of the
      two copies, the marker included), and three `SOUL.md auth=bad 404` requests.
   8. **A 302 is not followed** (every file redirects to `/redirect-target/<file>` on the stub,
      which would answer 200): exit 1 on an empty home, `SOUL.md: failed: HTTP 302 (3 attempts)`,
      nothing written, three `SOUL.md auth=ok 302` requests and none for the target.
   9. **An `http://` URL**: admission refuses one first (the XRD's pattern, above); the script is
      the second layer and is handed one directly: `HERMES_CONTEXT_BUNDLE_URL does not start with
      https://`, exit 1 on an empty home, nothing written, an empty request log.
   10. **The URL changed** (a copy of the home of line 5; the URL is the bundle's with `-moved`
      appended, a path the stub answers 404 on, with the right token): exit 1, last line
      `context-bundle: fetch failed and the files on the volume are from another bundle URL;
      nothing is kept`, three `SOUL.md auth=ok 404` requests at the other path, and the home
      unchanged: a listing of its entries (each directory with its mode, each file with its mode
      and sha256, each link with its target), taken before the run, equals the one taken after,
      and the four files still hold `bundle-one <file>` beside the marker of the first URL.
   11. **A second success** (the label `bundle-two`, the home of line 5): exit 0 and the four
      files hold `bundle-two <file>`, mode 644, a marker, nothing else.
   12. **`context` is a symbolic link** to a directory outside the home, which holds a copy of
      the `context` directory of line 5 (so a marker of this very URL sits behind the link); the
      stub answers 200 to all four files. The script prints `refused to write: context is a
      symbolic link`, does not read the marker through the link, and ends with the "another
      bundle URL" line of line 10, exit 1. The outside directory's listing and hashes are what
      they were, it holds no `bundle-two` text, and the home holds the link and nothing else.
   13. **`SOUL.md` is a symbolic link** to a file outside the home, in a copy of the home of line
      5; the stub answers 200. The script prints `refused to write: SOUL.md is a symbolic link`
      and then, because the marker is a regular file that records this URL, `fetch failed; the
      files already on the volume are kept`, exit 0. The outside file and its directory are
      unchanged (listing and hash, no `bundle-two` text), and so is the home: the link is still
      a link and the three context files and the marker are those of line 5.
   14. **The temporary name is a symbolic link**: `.SOUL.md.bundle-tmp`, the name the script
      stages `SOUL.md` under, points at a file outside an otherwise empty home; the stub answers
      200. By design the script unlinks whatever has that name and creates its own file there
      (`O_EXCL`, `O_NOFOLLOW`), so the run succeeds: exit 0, `fetched and wrote 4 files`, the
      home as after any fetch (`bundle-two`, the marker, no `.bundle-tmp` name), and the outside
      file and its directory unchanged.
   15. **The identity file's variable is not set** (an empty home):
      `HERMES_CONTEXT_BUNDLE_IDENTITY_FILE is missing or empty`, exit 1, `first fetch failed and
      there is nothing to keep`, nothing written, an empty request log. In this run and the next
      four the stub would answer 200 to the right token, so "no request" is the script's doing.
   16. **The file does not exist**, on a copy of the home of line 5: `the identity token could not
      be read`, an empty request log, then, because the marker records this URL, `fetch failed; the
      files already on the volume are kept`, exit 0, and the home's listing and hashes unchanged.
   17. **The file is empty** (an empty home): the same message, exit 1, nothing written, an empty
      request log.
   18. **A line break inside the token** (an empty home): as line 17; the value would otherwise
      reach a request header.
   19. **A file over 16 KiB** (an empty home; 18000 bytes of allowed characters, so only the size
      is wrong): as line 17.
   20. **The token replaced between two attempts** (an empty home; the stub's mode `rotate`): the
      file holds the wrong token, and the stub puts the right one in its place before it answers
      the first request with 404. The log must be `SOUL.md auth=bad 404`, `SOUL.md auth=ok 200`
      and the other three files once each, `auth=ok 200`; the script prints `SOUL.md: HTTP 200, <n>
      bytes (attempt 2 of 3)` and ends as after any fetch, exit 0. So it reads the file again for
      each attempt.
   21. **A 403 on the home of line 5** (a copy of it; the same URL, the right token, the stub's
      mode `refuse`): exit 1, last line `context-bundle: refused by the server (HTTP 403); the
      agent is not started and the files on the volume are left as they are`, the line `SOUL.md:
      failed: HTTP 403 (attempt 1 of 3, not tried again)`, and neither `the files already on the
      volume are kept` nor `nothing to keep`, though the marker records this URL (line 7 is the
      404 that keeps the files and exits 0 on such a home). The home's listing and hashes are
      unchanged, the four files still hold `bundle-one <file>` beside the marker, and the request
      log is exactly one line, `SOUL.md auth=ok 403`: no second attempt and no later file.
   22. **A 403 on an empty home**: exit 1 with the same last line and the same `SOUL.md` line,
      not `first fetch failed and there is nothing to keep`; nothing written, and the same
      one-line request log.
   23. **The deadline**, only with `VERIFY_SLOW_CONTEXT_BUNDLE=1` (one SKIP line that names the
      variable otherwise): the stub answers 200 for `SOUL.md` with no `Content-Length` and then
      sends one byte every 2 s for 45 s. The script gives an attempt up 30 s after it began, so:
      `SOUL.md: failed: deadline (3 attempts)`, exit 1, `first fetch failed and there is nothing
      to keep`, an empty home and three `SOUL.md auth=ok 200` requests. About 100 s.
   24. **A 403 with a state directory** (run `run-t`; a copy of the home of line 5, the stub's
      mode `refuse`, `HERMES_CONTEXT_BUNDLE_STATE_DIR` at an empty directory `state-t` of the
      scratch area): exit 1 with the last line and the `SOUL.md` line of line 21 and the same
      one-line request log; the home's listing and hashes, taken right after the run, are what
      they were before it; and the listing of the state directory is exactly one entry, the
      regular file `refused-by-server`, mode 600 and empty (its sha256 is that of no bytes).
   25. **A failure that is not a 403, after that one** (run `run-u`; the same home and the same
      state directory, the right token, the stub's mode `missing` for `SOUL.md`, so 404): exit 1,
      last line `context-bundle: refused earlier in this pod (HTTP 403) and this fetch failed;
      the agent is not started and the files on the volume are left as they are`, the line
      `SOUL.md: failed: HTTP 404 (3 attempts)`, and neither `the files already on the volume are
      kept` nor `nothing to keep`: without the earlier refusal this failure on this home is the
      kept-files exit 0 (line 7). The home's listing is still the one from before line 24, the
      file `refused-by-server` is still there, and the request log is three `SOUL.md auth=ok 404`.
   26. **A fetch that succeeds, after that one** (run `run-v`; the same two directories, the
      label `bundle-two`): exit 0, `fetched and wrote 4 files`, the four files hold `bundle-two
      <file>` beside a marker, the stub saw the four paths once each, and the state directory's
      listing is empty: the file is gone.
   27. **A 403 for a later file** (run `run-w`; a copy of the home of line 5, no state
      directory, the stub's mode `refuse` with the file name `system_prompt.md`, so `SOUL.md` and
      `soul.md` answer 200): exit 1 with the last line of line 21, the line `system_prompt.md:
      failed: HTTP 403 (attempt 1 of 3, not tried again)`, neither marker verdict, a request log
      of exactly `SOUL.md auth=ok 200`, `soul.md auth=ok 200` and `system_prompt.md auth=ok 403`
      (no second attempt, no request for `doctrine.md`), and the home's listing and hashes
      unchanged, its four files still `bundle-one <file>`: the two downloaded files were not
      written.
   28. No output of any run holds a piece of one of the four token values (`grep -F -f` with a
      pattern file, never an argument).

   The runs are named `run-a` to `run-w` in the scratch directory, in the order they are made;
   `run-s` is the opt-in deadline run. Lines 5 to 22 are the verdicts on `run-a` to `run-r`
   (line 5 `run-a`, 6 `run-b`, 7 `run-c`, 8 `run-d`, 9 `run-e`, 10 `run-f`, 11 `run-g`, 12 to 14
   `run-h` to `run-j`, 15 to 20 `run-k` to `run-p`, 21 `run-q`, 22 `run-r`), line 23 on `run-s`
   and lines 24 to 27 on `run-t` to `run-w`.

   After a FAIL of lines 5 to 27 the run's exit status, output and request log go to stderr on
   one line; the output is withheld if it holds a piece of a token value. The five runs that fail
   on a 404 or a 302 take about 4 s each (three attempts, 2 s apart); the four runs that end on a
   403 make one attempt at the refused file and take no pause.

   What was run: on 2026-12-17, `verify` of commit `04ad60a` with the opt-in, 454 PASS, 0 FAIL, 6
   SKIP, on an unwrapped plane; that commit had none of the four lines on the token's audience,
   namespace and name. With them: 458 PASS, 0 FAIL, 6 SKIP, the same day
   and the same way. Before the token was the pod's own (a static bearer
   token from a Secret of its own), the part had 39 lines, 40 with the opt-in, and passed on
   2026-12-15 in a `verify` of 440 PASS, 0 FAIL, 7 SKIP (441 / 0 / 6 with the opt-in), with the
   documented fake tokens and an unwrapped plane; those figures say nothing about the lines that
   changed. The two 403 lines (21 and 22) and the two lines on the `hermes` container's
   `resources` (one in step 3, one in the rendering above) were added on 2026-12-21 and are in
   none of these runs; with them a `verify` passed on 2026-12-21 with 461 PASS, 0 FAIL, 7 SKIP
   (the opt-in was not set), with the documented fake tokens. That run was of the previous set
   of checks: the four lines 24 to 27 were added after it, with changes to lines that existed
   (the init container's command `/usr/bin/python3 -I -c` with the script as `command[3]`, its
   fourth variable, the volume `context-state` and its mount, and the runs made as `python3 -I -c`).
   With all of these a `verify` passed on 2026-12-23 with 465 PASS, 0 FAIL, 7 SKIP (the opt-in
   was not set), with the documented fake tokens.

   **The sign-in proxy** (`spec.access`; `workload_access_probe`, section 3a2 of
   `workload_probe`). Two fixtures and one derived Workload beside `probe-hermes`, which they are
   compared with; all three are deleted again at the end of the part, so the steps after it see
   the Workloads they saw before. 91 lines, in six groups, on a host with `python3` where the
   harness does not run as root: 91 checks and no SKIP line. (Before the review round of PR #57
   the part had 66 lines, and in its first run, before the script took its two paths from the
   environment, 59: 58 checks and one SKIP line.) When the seven Objects of a fixture do not
   appear, the lines on what they carry are not run (no SKIP line, nothing counted: the one FAIL
   prints the Workload's conditions, where a template that does not render says why); for
   `probe-access` that also leaves out the scripts and the removal. The lines that compare a
   proxy container with the pinned image are left out the same way when that image could not be
   read off the minimal fixture's Deployment, whose own line has then failed.

   - *The CRD and admission* (28 lines). The first line is a guard on the **applied** CRD, not
     the XRD: an XRD stays `Established` when the API server refuses the CRD rendered from it,
     and the plane then keeps the old CRD and says nothing. So the line asks the CRD for three
     things only this tree's has: `spec.access.oidc.allowAnyAccount` of type `boolean`, two
     `x-kubernetes-validations` on `spec.access.session` and four on the items of
     `spec.access.publicPaths`; on a FAIL it prints what it read. The second line: the CRD
     carries `spec.access` (`host` and `oidc` required, `oidc` requiring `issuer` and
     `clientId`, the defaults `scopes ["openid"]` and `session {refreshInterval 2m, maxLifetime
     12h}`, the same two on the fields), `status.access.url` as a string, and **no** default for
     `spec.access.port` or `spec.access.proxyImage`, which the Composition fills in. Then 24
     server-side dry runs, each an admitted fixture with one thing wrong, made while no
     `probe-access` exists. Seventeen must answer with the message of a CEL rule:
     `workload-manifests.yaml` with an access block (`spec.access requires the hermes preset`);
     `port: 8080` (`with the hermes preset spec.access.port must be 9120`); `spec.hermes.host`
     equal to the block's host (`spec.access.host must differ from spec.hermes.host`);
     `scopes: [offline_access]` (`spec.access.oidc.scopes must contain openid`); `publicPaths:
     ["/"]` and `[/hooks/]` (`spec.access.publicPaths entries are exact paths and must not end
     with /`); `[/api]` and `[/api/health]` (`must not contain /api or a path under /api/`);
     `[/x/../y]` and `[/x//y]` (`entries must not contain .. or //`); `[/oauth2/sign_in]` (`must
     not contain a path under /oauth2/`); the block without `requiredClaims`, and with
     `requiredClaims: {}`, neither with `allowAnyAccount` (`spec.access.oidc requires
     requiredClaims, or allowAnyAccount: true`); the block with both
     (`spec.access.oidc.requiredClaims and spec.access.oidc.allowAnyAccount: true cannot be set
     together`); `refreshInterval: 0s` (`must be longer than zero`); and `refreshInterval: 12h`
     with the default lifetime, and `1h` with `maxLifetime: 1h`
     (`spec.access.session.refreshInterval must be shorter than
     spec.access.session.maxLifetime`). Seven must be refused by the schema and name their
     field: `issuer: "http://issuer.example.com"`; `clientId: "agent 1"`; a second entry in
     `requiredClaims`; the claim values `soul"1` and `soul$1`; `publicPaths: [healthz]`; and
     `refreshInterval: "1 minute"`. Two last lines are on the duration pattern, which takes each
     unit at most once and in the order h, m, s: `30m1h`, `1m1m` and `5d` are each refused with
     `refreshInterval in body should match` (Go's duration syntax, which the CEL rules parse
     with, would take the first two), and `1h30m` is accepted.
   - *Rendering* (`workload-hermes-access.yaml`; 21 lines with the apply, 20 without the table
     line, which runs only when the column-list check of setup step 1 passed). Seven Objects, the
     five of the preset without a host plus `accessconfig` and `accessingress` (the Objects
     `probe-access-accessconfig` and `probe-access-accessingress`; the names in the target
     cluster did not change); the two new Objects (a `v1 ConfigMap` `probe-access-access-proxy`
     and a `networking.k8s.io/v1 Ingress` `probe-access-access`, each depending on
     `probe-access-namespace`); the ConfigMap as applied, with exactly the keys
     `client-secret`, which is empty, and `oauth2-proxy.yaml`; that configuration **parsed**
     (`workload_access_proxy_config`: the text is placed under a key of a throwaway ConfigMap
     document and read back with jsonpath through `kubectl create --dry-run=client`, so text that
     is not YAML fails) and compared field by field: bind address `0.0.0.0:4180`, the one upstream
     `http://127.0.0.1:9120`, the `Authorization` header read from
     `/var/lib/access/token/bearer`, the provider's `clientID`, `clientSecretFile`,
     `code_challenge_method S256`, `scope`, `issuerURL`, `userIDClaim` and `emailClaim` `sub`,
     `insecureAllowUnverifiedEmail`, `audienceClaims ["aud"]`, and the required claim as
     `groupsClaim agent_owner` with `allowedGroups ["soul-1"]`; the pod template's annotation
     `checksum/access-config`, equal to the sha256 the harness computes of that text; the two
     init containers, `access-setup` and `access-secrets`, in that order and no other;
     `access-setup` (the agent's image, `/usr/bin/python3 -I -c`, its five variables as plain
     values and in order: `HERMES_HOME`, `HERMES_ACCESS_PUBLIC_URL`, `HERMES_ACCESS_IMAGE`, which
     is the agent's image, then `HERMES_ACCESS_HERMES_BIN=/opt/hermes/bin/hermes` and
     `HERMES_ACCESS_CONFIG_EXAMPLE=/opt/hermes/cli-config.yaml.example`; no `valueFrom` and no
     `envFrom`, so the list is all of its environment), then its security context (`ALL` dropped,
     exactly `CHOWN`, `DAC_OVERRIDE`, `SETUID`, `SETGID` added), resources and its one mount,
     `data`: it mounts neither volume of the secrets; `access-secrets` (the same image and
     command, exactly `HERMES_ACCESS_TOKEN_DIR` and `HERMES_ACCESS_COOKIE_DIR`, no `envFrom`),
     then its security context compared whole (`runAsUser 0`, `runAsGroup 0`, no privilege
     escalation, a read-only root filesystem, `ALL` dropped and nothing added, seccomp
     `RuntimeDefault`), its requests `20m` and `32Mi` under the limits `250m` and `64Mi`, and
     its two mounts, `access-token` and `access-cookie`: it does not mount `data`; the `hermes`
     container, which gains `HERMES_DASHBOARD_SESSION_TOKEN=file:/var/lib/access/token/session-token`
     and a read-only mount of `access-token`, keeps its one port 8642 and mentions neither `9120`
     nor `access-cookie`, `access-config` or `/etc/access-proxy`; the `access-proxy` container at
     the Composition's default image, as read off the minimal fixture's Deployment, with its
     arguments compared whole and in order (the ten fixed ones, `--cookie-samesite=lax` and
     `--cookie-name=__Host-oauth2_proxy` among them, with `--cookie-refresh=1m` and
     `--cookie-expire=12h`, then `--skip-auth-route=^/healthz$`,
     `--skip-auth-route=^/hooks/ping$` and `--skip-auth-route=^/v1\.0/ping$`, each an exact path
     anchored at both ends), then its port, probes, security context, resources, absence of any
     env and three read-only mounts; the pod's four volumes (the two `emptyDir`s in memory, 1Mi
     each); the Deployment's Object having no `dependsOn` on `probe-access-accessconfig` (with
     one, provider-kubernetes would keep its finalizer on that Object after the block is
     removed); the Service's ports `api 8642` and `access 4180`; the Ingress
     (class `nginx`, the host, `/` `Prefix` to port 4180, the host under `spec.tls` without a
     `secretName`), the only Ingress of the namespace; the Workload `Synced=True` with
     `status.access.url https://agent.example.com` and `status.objects 7`; the condition
     `AccessConfigured=True`, reason `Rendered`, its message naming the URL; `kubectl get -o wide`
     with `ACCESS` right after `PUBLISH` and the URL in the row, and neither in the default
     output; and every Object `Synced=True`, the Deployment's alone `Ready=False`.
   - *The defaults* (`workload-hermes-access-min.yaml`; 10 lines, the apply and the update among
     them; the first three are printed before the lines on what the full fixture carries,
     because the pinned image is read here). The same seven Objects with `status.access.url
     https://agent-min.example.com`; the pin: the `access-proxy` container of this Workload,
     which sets no `proxyImage`, runs an image with a tag other than `latest`, and the applied
     CRD has no default for the field, so the pinned tag is written in the Composition alone
     (the line prints the image; the proxy containers of both fixtures are compared with it);
     the stored `spec.access`, with the schema's defaults and only those (`ingressClassName
     nginx`, `scopes ["openid"]`, `2m`, `12h`, `publicPaths []`), the fixture's
     `allowAnyAccount true`, and neither `port` nor `proxyImage`; the configuration with scope
     `openid` and neither `groupsClaim` nor `allowedGroups`; exactly the ten fixed arguments,
     with `--cookie-refresh=2m`, `--cookie-expire=12h` and no `--skip-auth-route`; the Ingress
     without a `secretName`. Then the Workload is updated with `tlsSecretName: probe-tls` and a
     `contextBundle`: the Ingress must carry `secretName probe-tls`, and the Deployment the init
     containers `context-bundle`, `access-setup` and `access-secrets`, in that order, the last
     two with the environment, security context, resources and mounts they have without the
     bundle, with `status.objects 8`.
   - *The claim name* (2 lines). `probe-access-claim`, the full fixture with the claim named
     `agent.owner`, is admitted (admission does not check the keys of a map) and must be
     `Synced=False` with a message that holds `is not allowed; use 1 to 64 letters`, the
     template's `fail`.
   - *Unset and removed* (4 lines: one for `probe-hermes`, the apply of the removal and its
     verdict, and the deletion of the three Workloads, which is printed last). `probe-hermes`,
     which sets no `spec.access`, has one container, no init container, no volume but `data`, no
     pod-template annotation, one Service port, none of the two Objects, no ConfigMap, no second
     Ingress, no `status.access` and no `AccessConfigured` condition. Then `probe-access` is
     applied without its access block: within 180 s the two Objects, the ConfigMap, the Ingress,
     the proxy's container and both init containers, the three volumes, the annotation and the
     Service port must be gone, `status.objects` be 5, `status.access.url`
     empty and the condition `AccessConfigured=False` with reason `NotRequested`. Whether
     `status.access` is then absent or an object with an empty `url` is not asserted; the line
     says which it saw (`status.access is absent` in the run below). At the end the three
     Workloads are deleted, and their Objects and target namespaces must go with them.
   - *The scripts* (26 lines and no SKIP line; 20 and 1 SKIP line when the harness runs as root;
     one SKIP line for all of it without `python3` on the host). The pod has two init
     containers for the block, and each one's script is `command[3]` of its container, found by
     the container's name (`workload_init_script`, which the context-bundle part uses too),
     written to a file as the API server stored it and run with `python3 -I -c`, as the pod
     starts it. The first four lines are the two extractions; that the scripts keep to their
     halves (the import lines of `access-secrets` are exactly `os`, `secrets` and `sys`, so it
     has no module to start a program with, and `access-setup` does not import `secrets` and
     names neither directory variable of the secrets nor a path under `/var/lib/access`); and
     the runs themselves, 21 of them by `workload_access_setup_runs`, with the harness's secrets
     dropped from their environment: 17 of `access-setup` and 4 of `access-secrets`. The
     verdicts are numbered here, in the order they are printed. `access-setup` reads the agent's
     image (`HERMES_ACCESS_IMAGE`, which it only hashes into its marker) and the paths of the
     two files of the image it uses from its environment, `HERMES_ACCESS_HERMES_BIN` and
     `HERMES_ACCESS_CONFIG_EXAMPLE`, with no default, so each run names stand-ins in the scratch
     directory: a one-line example file, and a `/bin/sh` program that appends one line per call
     to a file beside it (the number of its arguments, the `HERMES_HOME` and `HOME` it saw, a
     letter for each of the script's `HERMES_ACCESS_*` variables it was given, and its
     arguments) and exits 0, or 7 when it is asked to set a chosen key. It prints nothing and
     edits no `config.yaml`. The harness's user is not root, and then the script changes no
     owner and starts `hermes` as the caller. `access-setup` writes no secret and is given no
     directory for one; the marker's digest is the sha256 of four lines, `image=<the image>`
     and the three wanted settings, which the harness computes itself.
     1. `run-a`, a volume as a second boot finds it (a `config.yaml` and the marker
        `.access-config` with that digest): exit 0 and the line that `hermes config set` is
        skipped; nothing is set and nothing is said of a secret.
     2. `run-b`, the same volume again: the same line, the volume unchanged, and the stand-in
        the two runs named never started.
     3. `run-c`, a marker for other settings and a path for `hermes` that names nothing: exactly
        `setting webapp.enabled ...`, then exit 1 with `access-setup: failed: setting
        webapp.enabled could not be started: FileNotFoundError`, the marker removed,
        `config.yaml` kept.
     4. `run-i`, a first boot on an empty volume: exit 0 and exactly five lines; `config.yaml`
        is the example, byte for byte, mode 644; the stand-in was called three times, once each
        and in this order, with the four arguments `config set webapp.enabled true`, `config set
        webapp.host 127.0.0.1` and `config set webapp.public_url https://agent.example.com`,
        with `HERMES_HOME` and `HOME` the volume and none of the script's own variables; the
        marker `.access-config` (mode 644) is the one line `settings-sha256: ` and the digest
        the harness computes; the volume holds nothing else.
     5. `run-j`, a second run on that volume: exit 0 and exactly the one line that `hermes
        config set` is skipped; the stand-in's record is still the three calls of `run-i` (the
        marker the script wrote itself is taken for set); the volume is entry for entry what
        `run-i` left.
     6. `run-k`, the same volume with the address `https://other.example.com`: exit 0 and
        exactly four lines (no copy); three more calls, the third with the new address; the
        marker is the digest for that address and differs from the one `run-i` left.
     7. `run-q`, the same volume and that address with `HERMES_ACCESS_IMAGE` changed to
        `registry.example.com/hermes-agent:other` (a name that is only hashed; nothing pulls
        it): exit 0 and exactly four lines; three more calls with the same three values, nine in
        all; the marker is the digest for that image and differs from the one `run-k` left;
        `config.yaml` is still the example. A new agent image makes the three calls again.
     8. `run-l`, a stand-in that exits 7 on `webapp.host`, on a volume whose marker records other
        settings: exit 1 and exactly three lines, the last `access-setup: failed: setting
        webapp.host failed with exit code 7`; two calls and no third; the marker removed and none
        written, `config.yaml` kept. Lines 3 to 8 are one SKIP line when the harness runs as
        root: the script would then start `hermes` as uid 10000, which cannot reach a program in
        the scratch directory (mode 700).
     9. `run-d`, an empty volume and a path for the example that names nothing: exit 1 with
        `failed: the image has no readable <that path>`, nothing written.
     10. to 13. `run-e` to `run-h`, four refusals, each exit 1 with its `access-setup: failed:`
        line: an `http://` address (`HERMES_ACCESS_PUBLIC_URL is not https:// and a DNS name`);
        `HERMES_HOME` not set (`HERMES_HOME is missing or empty`); `config.yaml` a symbolic link
        to a file outside the volume (the link and the outside directory unchanged);
        `HERMES_ACCESS_IMAGE` not set on an empty volume, which stays empty
        (`HERMES_ACCESS_IMAGE is missing or empty`).
     14. to 17. `run-m` to `run-p`, the four refusals of the two paths, each on an empty volume
        that must stay empty, exit 1 and that one line alone: both variables unset
        (`HERMES_ACCESS_HERMES_BIN is missing or empty`, the first the script asks for);
        `HERMES_ACCESS_CONFIG_EXAMPLE` unset (`HERMES_ACCESS_CONFIG_EXAMPLE is missing or
        empty`); both relative (`HERMES_ACCESS_HERMES_BIN is not an absolute path`); the example
        alone relative (`HERMES_ACCESS_CONFIG_EXAMPLE is not an absolute path`).
     18. `sec-a`, `access-secrets` with two empty directories: exit 0 and the one line
        `access-secrets: wrote a new session token and a new cookie secret for this start of the
        pod`; `session-token` of 64 URL-safe characters without a line break, `bearer` equal to
        `Bearer ` and that token (71 bytes), `cookie-secret` of exactly 32 characters, all three
        mode 444, nothing else in the two directories.
     19. `sec-b`, the same two directories again: the same line, and the three files replaced,
        each with another content.
     20. `sec-c`, `HERMES_ACCESS_TOKEN_DIR` not set: exit 1 and the one line `access-secrets:
        failed: HERMES_ACCESS_TOKEN_DIR or HERMES_ACCESS_COOKIE_DIR is missing or empty`; the
        cookie directory, which was named, gets no file.
     21. `sec-d`, a cookie directory that does not exist: exit 1 and the one line
        `access-secrets: failed: a directory for the secrets is missing`; the token directory
        gets no file either.
     22. No output of any run of either script holds one of the four generated values (the token
        and the cookie secret of `sec-a` and `sec-b`), and all four were there to compare with.

     The host runs cannot show the order of the pod: that a failed `access-setup` keeps
     `access-secrets` from running is the kubelet's rule for init containers, and no Pod runs
     here. The fixed SKIP line of the first run of this part (the runs with a stand-in for
     `hermes`, which the script's two constant paths then ruled out) is gone: the Composition
     was changed to read both paths from the environment, and lines 4 to 8 and 14 to 17 are
     those runs.

   What was run, before the review round: on 2026-12-29, two `verify` runs of the working tree
   of branch `phase-3/workload-access` (uncommitted), each on an unwrapped plane and without the
   two tokens given to `verify` (so the token-dependent parts were SKIP lines). The first, as of
   the first state of this part (the script's two paths still constants): 472 PASS, 0 FAIL, 11
   SKIP, with the 59 lines the part then had, 58 PASS and its one SKIP line. It was the first
   run of the block's XRD and Composition. The second, on a plane restarted on the Composition
   that reads the two paths from the environment: 480 PASS, 0 FAIL, 10 SKIP, with all 66 lines
   the part then had, 66 PASS and no SKIP line; the host had `python3` and the harness's user
   was not root, so all sixteen runs the one script then had were made. Two later runs of that
   state, with the two documented fake tokens given to `verify`, each ended 530 PASS, 1 FAIL,
   7 SKIP: the line "removing spec.access" was not reached within 180 s, because the Deployment
   Object then had a `dependsOn` on the Object of the ConfigMap (then named
   `probe-access-access-config`), and provider-kubernetes keeps its referred-by finalizer on a
   referenced Object after the reference is dropped, so that Object stayed in deletion (and
   later held the namespace `workload-probe` in `Terminating`). The two runs without tokens had
   passed that line on timing. The Composition no longer has that `dependsOn`, the line that
   asserted it now asserts its absence, and the last run of that state, on a plane restarted on
   that Composition and with the fake tokens: 531 PASS, 0 FAIL, 7 SKIP, all 66 lines of this
   part PASS.

   What was run, in the review round of PR #57 (two init containers, the renamed Objects, the
   new rules of the XRD; the part as described above): one `verify` on 2026-12-29 of the
   uncommitted working tree, on an unwrapped plane the central thread had started on the new
   XRD and Composition, and without the two tokens given to `verify`: 505 PASS, 0 FAIL, 10
   SKIP, with all 91 lines of this part PASS and no SKIP line among them; the host had
   `python3` and the harness's user was not root, so all 21 runs of the two scripts were made.
   These figures are the count of the implementer of that round, taken from the run's output.
   The final run of that state, on a plane restarted on it and with the two documented fake
   tokens: 556 PASS, 0 FAIL, 7 SKIP.
   The part was not run after an interrupted run, and the root variant (20 lines and one SKIP
   line for the scripts) was not run at all.
4. **openclaw preset.** 37 check lines (29 for `probe-openclaw`, 8 for `probe-openclaw-min`).
   Admission first, seven server-side dry runs of
   `workload-openclaw.yaml` with one thing wrong, made while no `probe-openclaw` exists (so each is
   a create): without its `openclaw` block (refused with `spec.openclaw is required when preset is
   openclaw and not allowed otherwise`); with the block renamed `hermes` and its `trustedProxies`
   line dropped, a field the hermes block does not have and the API server would reject as unknown
   before any rule ran (the refusal must carry
   `spec.hermes is required when preset is hermes and not allowed otherwise`); with a `publish`
   block (`targetRef: {name: probe-website}`) appended (`spec.publish requires the hermes preset`);
   with `host: "u:p@evil.example"` (the refusal must name `spec.openclaw.host`); without its
   `tlsSecretName` line, `trustedProxies` kept (`spec.openclaw.host requires
   spec.openclaw.tlsSecretName`); without its `trustedProxies` line, `tlsSecretName` kept
   (`spec.openclaw.host requires spec.openclaw.trustedProxies`); with `image: ""` added (the
   schema's `minLength`; the refusal must name `spec.openclaw.image` and say `at least 1 chars
   long`). Then the
   default of `spec.openclaw.image` is read from
   the applied CRD `workloads.platform.railway.crossplane.io` and must be a tagged image other than
   `:latest`; the Deployment is compared with that value, so the pinned tag is written in the XRD
   only. Then applies the fixture and waits for the seven Objects `namespace`, `secret`, `config`,
   `pvc`, `deployment`, `service`, `ingress`; for the XR to be `Synced=True` with `status.objects
   7`, `status.endpoint https://openclaw.probe.invalid` and `status.targetNamespace
   workload-openclaw`; for the namespace's `pod-security.kubernetes.io/enforce=baseline` label; for
   the key list of `workload-openclaw/probe-openclaw-env` to equal that of
   `workload-probe/openclaw-probe-env` and to be exactly `ANTHROPIC_API_KEY`,
   `OPENCLAW_GATEWAY_TOKEN`; for ConfigMap `probe-openclaw-config` to hold exactly the keys
   `AGENTS.md` and `openclaw.json`, and for `openclaw.json` to parse as JSON with `gateway.bind
   lan`, `gateway.port 18789`, `gateway.auth.mode token`, `gateway.controlUi.allowedOrigins
   ["https://openclaw.probe.invalid"]` and `gateway.trustedProxies ["10.244.0.0/16"]` (the
   fixture's list). The harness needs no JSON tool for that: the text is placed
   as a field of a throwaway document and read back with `kubectl create --dry-run=client -o
   jsonpath`, which sends nothing and fails on text that is not JSON (`workload_openclaw_gateway`).
   Then `deployment/probe-openclaw` with `replicas 1`, strategy `Recreate`, Pod `fsGroup 1000`,
   the one init container `init-config` at `busybox:1.38` and the one container `gateway` at the
   CRD's default image; `automountServiceAccountToken: false` and, on `gateway`, `runAsNonRoot:
   true`, `runAsUser: 1000`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`,
   `capabilities.drop: [ALL]` and no `add`; on `init-config`, `runAsNonRoot: true`, `runAsUser:
   1000`, `runAsGroup: 1000`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`,
   `capabilities.drop: [ALL]` and no `add`; the volume `openclaw-home` mounted at `/state-volume`
   with no `subPath` in `init-config` and at `/home/node/.openclaw` with `subPath: home` in
   `gateway`, which also mounts `tmp-volume` at `/tmp` with `subPath: gateway-tmp`; three fixed
   strings of the `init-config` script, `mkdir -p /state-volume/home && chmod 0700
   /state-volume/home` and the two seed-if-missing copies of `openclaw.json` and
   `workspace/AGENTS.md` into `/state-volume/home`; on `gateway` again, `envFrom` the Secret
   `probe-openclaw-env` and nothing
   else, requests `250m`/`512Mi` and limits `1`/`2Gi` (the fixture sets no `resources`);
   `service/probe-openclaw` with port and targetPort `18789`; `ingress/probe-openclaw` with the
   host, TLS Secret `probe-tls` for that host, backend `probe-openclaw:18789` and the annotations
   `nginx.ingress.kubernetes.io/proxy-read-timeout` and `proxy-send-timeout` at `"3600"`; and all
   seven Objects `Synced=True`, `deployment` `Ready=False` (no nodes) and the other six
   `Ready=True`.

   **Host and trustedProxies fixed at creation.** The XRD's two transition rules compare with the
   stored object, so they are tried on the applied XR: three more server-side dry runs of
   `workload-openclaw.yaml`, now updates of `probe-openclaw`. One has `host:
   openclaw2.probe.invalid` and one is without its `host` line; both keep `tlsSecretName` and
   `trustedProxies` (each allowed without `host`), so only the host transition rule can refuse
   them, and both refusals must carry `spec.openclaw.host cannot be changed after creation`. The
   third has `trustedProxies: [10.245.0.0/16]` and must be refused with
   `spec.openclaw.trustedProxies cannot be changed after creation`. A dry run stores nothing; one
   more line reads `spec.openclaw.host` and `spec.openclaw.trustedProxies` back and requires
   `openclaw.probe.invalid` and `["10.244.0.0/16"]`.

   **Without a host.** Applies `workload-openclaw-min.yaml` and waits for exactly the six Objects
   `namespace`, `secret`, `config`, `pvc`, `deployment`, `service` (no `ingress`); for the XR to be
   `Synced=True` with `status.objects 6`, `status.endpoint
   http://probe-openclaw-min.workload-openclaw-min.svc:18789` and `status.targetNamespace
   workload-openclaw-min`; for `deployment/probe-openclaw-min` and `service/probe-openclaw-min` to
   exist in `workload-openclaw-min` while listing its Ingresses succeeds and returns none; for
   `openclaw.json` to parse with `gateway.bind lan`, `gateway.port 18789`, `gateway.auth.mode
   token`, no `gateway.controlUi.allowedOrigins` and no `gateway.trustedProxies`; and for the
   `gateway` container to have
   memory request and limit `768Mi` (the fixture's `resources.memory`) with the default CPU,
   request `250m` and limit `1`. Last, one more update dry run: the fixture with `host:
   added.probe.invalid`, `tlsSecretName: probe-tls` and `trustedProxies: [10.244.0.0/16]` inserted
   must be refused with the host transition message. The API server answers this one with both
   transition messages (the list is new as well); a host cannot be added in a way that only its
   own rule refuses, since without the list the host-requires-trustedProxies rule answers too.
5. **helm preset.** Applies `workload-helm.yaml` and reads the composed Release's spec:
   `chart.name ingress-nginx`, `chart.version 4.13.0`, `chart.repository
   https://kubernetes.github.io/ingress-nginx`, `namespace workload-helm`, `providerConfigRef
   ProviderConfig/local`. Without `VERIFY_LIVE_HELM=1` the install is one SKIP line and the XR is
   deleted at once; with it, the Release must reach `Ready=True` within 300 s and, after the XR is
   deleted, be gone within 180 s.
6. **publish.railway, admission** (on any plane; server-side dry runs, an admitted apply is the
   failure and the refusal must carry the rule's message or name the field). First the CRD
   `railwaypublishtargets.platform.railway.crossplane.io` must be `Established`. Then ten cases,
   one check line each, every one an admitted fixture with one thing wrong:
   1. `workload-publish.yaml` without its `tlsSecretName` line;
   2. `workload-manifests.yaml` with a `publish` block (`targetRef: {name: probe-website}`)
      appended;
   3. `workload-publish.yaml` with `host: "u:p@evil.example"`;
   4. with `variableName: DATABASE_URL` (reserved; the first name of the XRD's list);
   5. with `variableName: POSTGRES_URL` (reserved; the last name of that list);
   6. with `variableName: PROBE_PUBLISH` (no `_ENDPOINT` or `_URL` suffix);
   7. renamed `9probe-publish` (no `variableName`, so the default would be derived from a name that
      starts with a digit; the first root rule);
   8. renamed `railway-probe-publish` (no `variableName`, so the default would start with the
      reserved prefix `RAILWAY_`; the second root rule);
   9. `railwaypublishtarget.yaml` listing `RAILWAY_X_URL` (reserved prefix);
   10. `railwaypublishtarget.yaml` listing `DATABASE_URL` (reserved name).

   The reserved-name list exists twice, in the XRD (`variableName`) and in the target's CRD
   (`variableNames`), kept in sync by hand; cases 4, 5, 9 and 10 touch both copies, so a name
   dropped from either is likely, not certain, to fail `verify`: only the names above are tried.
7. **publish.railway, round trip** (only behind the fake-token gate, one SKIP line otherwise). One
   XR, `probe-publish`, is taken through every state; composed resources are one Secret and one
   Variable with the same name, `railway-publish-<readable>-<hash>`, which `verify` derives the
   way the Composition does (`workload_publish_name`) and prints in its check lines and in the
   SKIP line: `<readable>` is the target name, a dash and the variable name lower-cased with `_`
   as `-` (cut to 228 characters, `-` and `.` trimmed from both ends), here
   `probe-website-probe-publish-endpoint`; `<hash>` is the first 8 hex characters of the sha256 of
   `<target>/<VARIABLE>`, here of `probe-website/PROBE_PUBLISH_ENDPOINT`
   (`printf '%s' "probe-website/PROBE_PUBLISH_ENDPOINT" | sha256sum | cut -c1-8`). Below,
   `<suffix>` stands for `<readable>-<hash>`.
   1. Applies both targets.
   2. **Refusals, nothing composed.** Three edits of the Workload, each waited for 120 s and each
      requiring the exact `status.publish` line, an empty `status.publishedVariable`,
      `Published=False` with reason `Refused`, and no Secret and no Variable labelled with the XR:
      `targetRef probe-missing` gives `refused: no RailwayPublishTarget named probe-missing`;
      `targetRef probe-closed` gives `refused: namespace workload-probe may not use target
      probe-closed`; `variableName: PROBE_OTHER_ENDPOINT` on `probe-website` gives `refused:
      variable PROBE_OTHER_ENDPOINT is not permitted on target probe-website`.
   3. **Allowed.** Applies the fixture as it is; waits 120 s for the six hermes Objects, 180 s for
      the Secret to hold `https://hermes.probe.invalid` (`data.value` base64-decoded) and the
      Variable to carry `forProvider.name PROBE_PUBLISH_ENDPOINT`, `valueSecretRef {name: <the
      Secret>, key: value}` and the `serviceId` and `environmentId` read from the target itself;
      then that the XR composed exactly those two, both named `railway-publish-<suffix>`, under the
      composition-resource-names `publish-secret-<suffix>` and `publish-variable-<suffix>`; then
      `status.publish published`, `status.publishedVariable PROBE_PUBLISH_ENDPOINT` and
      `Published=True`; then `status.publishedValue https://hermes.probe.invalid`.
   4. **The provider's refusal.** Waits 180 s for the Variable's `Synced=False` with an
      authorization message (the real Railway API refusing the fake token; a Terraform init or
      mirror failure is a FAIL and the message is printed).
   5. **`status.endpoint` tampering.** Patches `https://tampered.probe.invalid` into the XR's
      status subresource, then samples the Secret once a second until `status.endpoint` is back at
      `https://hermes.probe.invalid` (the evidence that the reconcile ran): any sample with another
      value fails the check.
   6. **Freeze.** Empties the target's `allowedNamespaces` with a merge patch; samples the Secret
      (it must never change) until, within 120 s, the XR reports `refused: namespace workload-probe
      may not use target probe-website; existing variable retained, no further updates`, still
      names `status.publishedVariable` and has `Published=False` with reason `Retained` (the
      reason of a refusal over a retained pair; a `pending` verdict over one keeps `Pending`, which
      the probe cannot hold still to assert); checks the Secret and the Variable again, field by
      field, and that `status.publishedValue` is still `https://hermes.probe.invalid`.
      **Hand edit:** patches the frozen Secret's `data.value` to the base64 of
      `https://edited.probe.invalid` (computed in the shell; a URL, not a secret) and waits 120 s
      for the Secret to hold `https://hermes.probe.invalid` again, which the Composition restores
      from `status.publishedValue` and not from the Secret; then `status.publishedValue` must be
      unchanged, and the verdict, the reason and the Variable as before the edit.
      **Host change:** changes `spec.hermes.host` to `hermes2.probe.invalid` and samples the Secret
      until `status.endpoint` shows the new host: the Secret must stay at the old URL, the verdict
      must still be the retained one and `status.publishedValue` the old URL.
      **Re-grant:** grants the namespace again and waits 180 s for the Secret to hold
      `https://hermes2.probe.invalid`, then for `published` and `Published=True`, then for
      `status.publishedValue https://hermes2.probe.invalid`.
   7. **One writer.** Applies `probe-publish-second`: the fixture with another name, target
      namespace `workload-publish-second`, host `second.probe.invalid` and an explicit
      `variableName: PROBE_PUBLISH_ENDPOINT`. Samples the first Secret (it must never leave
      `https://hermes2.probe.invalid`) until, within 180 s, the second XR's Ingress Object is Ready,
      the second XR is `Synced=False`, and the Secret and the Variable still carry
      `crossplane.io/composite=probe-publish`. Deletes the second XR, waits for its Objects and
      namespace to go, and checks the first pair once more.
   - **Removal** (after sub-step 7). Applies the fixture without its `publish` block and waits
     120 s for no Secret and no Variable labelled with the XR, empty `status.publish`,
     `status.publishedVariable` and `status.publishedValue`, and `Published=False` with reason
     `NotRequested`.
   - **Teardown of the round trip,** on every path out of it (a failed setup step ends it early):
     deletes both XRs and requires their composed resources and target namespaces to be gone
     (finalizers stripped after 60 s if a provider cannot finish), then deletes the two
     cluster-scoped targets by name and requires them gone. Nothing else would remove them.
8. **Admin dashboard** (six check lines, or one SKIP line when `jq` is not installed on the host:
   `hack/admin-dashboard.sh` needs it and nothing else in `verify` does). The XRs of steps 1, 3
   and 4 still stand. The script runs as the read-only identity the supervisor runs its own
   generator as: the kubeconfig `.work/native/home/kubeconfig-dashboard` (client certificate CN
   `control-plane-dashboard-reader`, Group `control-plane:dashboard-readers`), not the admin one,
   so a passing page proves the page renders under those rights. The supervisor writes that
   kubeconfig only when it starts the dashboard; when it does not (`CONTROL_PLANE_DASHBOARD` not
   `true` for `verify`, or no GNU `timeout` on the host), checks 1 to 5 are one SKIP line that
   says why and check 6 still runs. `verify` makes a scratch directory under `.work/native`
   and, as check 1, server-side applies a `Role` and a `RoleBinding` `local-dashboard-reader` in
   `workload-probe`: `get` on the Secret `local-kubeconfig` alone (`resourceNames`), for the Group
   `control-plane:dashboard-readers`. That identity reads no Secret except by name, through the
   pair the `KubernetesCluster` Composition composes per cluster; `ProviderConfig` `local` is no
   `KubernetesCluster`, so the harness applies the same pair for it by hand (it goes with the
   namespace in step 11). It then applies
   `probe-dashboard-pod.yaml` into `workload-target`, the target namespace of `probe-manifests`:
   the plane composes no Pod (no Deployment controller runs), so this bare Pod is what gives the
   page a pod row. With no scheduler it is never bound to a node and stays `Pending`. Creating it
   is not a check of its own: if it fails, the cause goes to stderr and check 3 fails on the
   missing row. `verify` then runs `hack/admin-dashboard.sh --kubeconfig <the read-only
   kubeconfig-dashboard> --namespace workload-probe --output <scratch>/index.html` with `KUBECTL`
   set to the harness's kubectl and `XDG_RUNTIME_DIR` set to an empty directory of the scratch
   area (the first place the script puts its private kubeconfig directory). After the checks on
   the page it deletes the Pod (it has no finalizer and no node, so it goes at once and step 11
   still proves what the Workloads' own deletion removes), runs the self-test, and removes the
   scratch directory.
   1. The `Role` and `RoleBinding` `local-dashboard-reader` apply (above). The run is made
      whether or not this passed; without the pair check 3 fails on "pods unavailable".
   2. The script must exit 0. Checks 3 to 5 run only then (no SKIP line, nothing counted: this
      FAIL already reports the cause); after a FAIL the last lines the script printed go to
      stderr, unless they look like credentials.
   3. The page content, asserted on the page's `data-*` attributes (the contract stated in the
      script's render program) and on plain text, never on a tag or a class. The page must hold
      `data-namespace="workload-probe"`; `data-workload="probe-manifests"
      data-preset="manifests"`, and the same pair for `probe-hermes` with `hermes` and
      `probe-openclaw` with `openclaw`; `data-cluster="local"` and the text "not a
      KubernetesCluster of this plane" (the fixtures' `clusterRef.name: local` matches no
      `KubernetesCluster`). It must not hold "pods unavailable": for every card the script
      resolved `ProviderConfig` `local` to the Secret `local-kubeconfig`, key `kubeconfig`
      (same namespace, and a kubeconfig inside the script's allow-list: inline client
      certificate and key, an `https://` server, inline CA data, and a `current-context` that
      names its one cluster and its one user), wrote it to a private temporary file and read
      the pod list of the card's target namespace with it, here on the plane itself: one raw
      read (`kubectl get --raw /api/v1/namespaces/<target namespace>/pods`) at the server the
      script vetted. It must hold `data-pod="probe-dashboard-pod" data-status="Pending"`, and
      the script's totals line must end in at least 1 pod and `0 clusters could not be read, 0
      pod lists could not be read)`: both counts, so that a namespace that alone could not be
      read (`Forbidden`, say) fails the check as an unread cluster does.
   4. Neither the page nor what the script printed may contain `client-key-data`,
      `client-certificate-data`, `BEGIN ` or `token:` (the Secret it read holds the plane's
      internal admin kubeconfig, the target cluster of `ProviderConfig` `local`), and the
      `XDG_RUNTIME_DIR` directory must be empty again, so the script removed its kubeconfig
      directory.
   5. The page must have mode 600.
   6. `hack/fixtures/admin-dashboard/selftest.sh` must exit 0, whether or not check 2 passed.
      It needs no plane: it runs the script against a stub kubectl with canned fake answers,
      once per case. The cases are the files of `hack/fixtures/admin-dashboard/cases/`, and the
      check requires every one of them `ok` (its name gives no number; a case file without
      expectations, or expectations without a file, fails the self-test). They cover
      `Unauthorized`, a timeout, kubeconfigs outside the allow-list, kubeconfigs whose current
      context does not name one of their clusters and one of their users, a Secret in another
      namespace, a missing key, an oversized and a malformed pod list, `Forbidden` on one of two
      namespaces, a shared target namespace and a cluster that is not Ready. It is run inside
      `verify` so that it is counted. The harness's kubectl is handed to it for `kubectl config
      view` alone, which only parses a file, so the allow-list is tested on what that kubectl
      version prints. After a FAIL its `not ok` lines and its count line go to stderr. The
      cases and what each asserts are in `hack/fixtures/admin-dashboard/README.md`.

   Checks 1 to 4 were added on 2026-12-06 and run on the harness plane that day, with the
   documented fake tokens: all four passed, in a run of 237 PASS, 0 FAIL, 2 SKIP for the whole of
   `verify` (the two skips are the opt-in live round trips). That run was before the Pod, the pod
   row in check 2 and check 5 existed; the self-test alone was run by hand on 2026-12-06 (13 of
   13 `ok`, jq 1.8.2, with kubectl 1.35.8 and 1.37.2 for `config view`). A harness run with all
   five checks followed the same day: 238 PASS, 0 FAIL, 2 SKIP. Those runs were before the raw
   pod read, the current-context rule, the pod-list count in check 2 and the four cases added
   to the self-test (17 cases, all `ok` by hand on 2026-12-06 with the same jq and kubectl
   versions); a harness run with them followed that day: 238 PASS, 0 FAIL, 2 SKIP. Those
   checks are numbered 2 to 6 now: check 1 (the `Role` for `local-kubeconfig`) and the run as
   the read-only identity instead of the admin kubeconfig were added on 2026-12-09 and run on
   the harness on 2026-12-09: 285 PASS, 0 FAIL, 2 SKIP, before the review fix round. The harness's target cluster is the plane itself, which
   has no scheduler and no kubelet, so a run proves the ProviderConfig, Secret and kubeconfig
   path, an answered pod list and the row of one `Pending` Pod, not a running pod from a real
   cluster.
9. **Admin dashboard endpoints** (`dashboard_endpoint_probe`; twenty-one check lines, plus four
   when the supervisor's log can be read, see below; one SKIP line for all of it when `jq` or
   `timeout` is not installed on the host, since the supervisor starts no dashboard without them,
   or when `verify` is given `CONTROL_PLANE_DASHBOARD` set to anything but `true`; one SKIP line for the
   public part alone when `CONTROL_PLANE_DASHBOARD_PUBLIC`, `RAILWAY_PUBLIC_DOMAIN` or
   `CONTROL_PLANE_DASHBOARD_PASSWORD` is not set, none of which the harness leaves unset). The harness turns
   the opt-in public listener on deliberately, with a random 32-character password generated by
   each `up` (kept in a mode 600 file under `.work/native/home` for `verify` and removed by
   `down`; a `CONTROL_PLANE_DASHBOARD_PASSWORD` the caller exports is used instead), the Host allow-list
   `control-plane.test` and `127.0.0.1:18097` (`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND`; the image binds
   `0.0.0.0` for Railway's edge), so a standard boot proves it without showing the page to the
   local network. This is the dashboard as the
   supervisor runs it (`control-plane.sh`, step 12), where step 8 runs the script by hand: the
   harness builds `./cmd/dashboard` into `.work/native/bin/dashboard`, and exports
   `CONTROL_PLANE_DASHBOARD_PORT=18096` (the image default is 8096), `CONTROL_PLANE_DASHBOARD_INTERVAL=10` (the
   supervisor's minimum; the image default is 60), `CONTROL_PLANE_DASHBOARD_RESTART_DELAY=2` (the image
   default is 60) and `CONTROL_PLANE_DASHBOARD_SCRIPT=<repo>/hack/admin-dashboard.sh`, so the supervisor
   starts the server on `127.0.0.1:18096` and a generator loop that rewrites
   `.work/native/home/run/dashboard/index.html` every 10 s, for all namespaces, and restarts
   either of them 2 s after it died (doubling, see check 16). Prerequisites on the host besides
   `jq`: GNU `timeout` (coreutils; the supervisor puts each run of the script under it) and
   `pkill` and `pgrep` (procps; the supervisor clears a dead generator's session with `pkill`,
   and check 19 reads that session with `pgrep`). The step sits here, inside the Workload probe,
   because the served page is asserted on a namespace that holds Workloads, and `workload-probe`
   still does until step 11. Check 1 guards the rest (no SKIP line, nothing counted: its FAIL
   reports the cause and stderr names the logs). In the order they run: checks 1 to 7 are the
   loopback endpoint as it stands, checks 8 to 14 the public listener, checks 15 to 21 the kill
   and restart path.
   1. The supervisor has a child process `.work/native/bin/dashboard` whose command line has
      `--listen 127.0.0.1:18096`, and `GET /healthz` on that address answers 200 with `ok`.
      Awaited up to 90 s: the step leaves the server running, so the wait only matters after a
      `verify` that was interrupted between a kill and the restart.
   2. `GET http://127.0.0.1:18096/` answers 200 with `Content-Type: text/html`, a body that holds
      `data-namespace="workload-probe"` (awaited up to six intervals, 60 s at least: the
      generator must have run since the namespace got its Workloads), and the headers
      `Content-Security-Policy` (with `default-src 'none'`), `Cache-Control: no-store` and
      `X-Frame-Options: DENY`. As in step 8, only `data-*` attributes and plain text are asserted.
   3. Refusals, each by its status and none with a `data-*` page marker in the body: a request
      with `Host: example.invalid` gets 421, a `POST /` gets 405, `/index.html` gets 404 and
      `/../etc/passwd`, sent with `curl --path-as-is`, gets 404.
   4. Every listening socket on port 18096 is bound to `127.0.0.1`, read from `ss -ltn`
      (`netstat -ltn` on a host without `ss`): a `0.0.0.0`, `[::]` or `*` listener, no listener
      at all, or neither tool, fails the check.
   5. `.work/native/bin/dashboard --listen 0.0.0.0:18098 --file <a file>`, run by hand under a
      5 s timeout, exits with status 2 and prints `refusing to start`. The refusal comes before
      any listen, so the port does not have to be free.
   6. The page file has mode 600 and its directory mode 700.
   7. `dashboard-generator.log` under the log directory holds at least one timestamped summary
      line of the script for that page (`<UTC time> admin dashboard: <page> (...)`), and neither
      that log nor the page as served in check 2 contains `client-key-data`,
      `client-certificate-data`, `BEGIN ` or `token:` (every run reads the kubeconfig Secret
      behind `ProviderConfig` `local`, as the read-only identity, through the `Role` of step 8).
      The generator runs with `.work/native/home/kubeconfig-dashboard`, the read-only identity
      (step 10 checks that), so check 2 proves the served page renders under those rights.
   8. The public listener is bound on `127.0.0.1:18097` and on no other address on that port
      (read from `ss -ltn`, `netstat -ltn` without `ss`). The harness binds it on loopback, so
      provider-helm's webhook stays the plane's only all-interfaces listener here.
   9. `GET /healthz` on port 18097 with `Host: control-plane.test` answers 200 `ok` without a
      password: Railway edge health checks and the supervisor's readiness wait need it.
   10. A foreign Host on the public listener gets 421, on `/` and on `/healthz` alike: the Host
      check comes before everything else (DNS rebinding).
   11. `GET /` without credentials gets 401 with `WWW-Authenticate: Basic realm="admin
      dashboard", charset="UTF-8"`, and a wrong password gets the same 401 with the same body
      (the refusal does not say which part was wrong). Credentials go to curl on stdin (`-K -`),
      never on its command line.
   12. `admin` with the password gets 200 `text/html` with the page (the `data-namespace`
      marker), the CSP and `Strict-Transport-Security: max-age=31536000` (the server sends HSTS on
      every public response, unit-tested in `cmd/dashboard`; the harness asserts it on this 200.
      TLS ends at Railway's edge, so the header is what the browser sees).
   13. The password stays out of argv and environments: the server's `/proc/<pid>/cmdline`
      carries `--password-file` and the path, and the password is nowhere in it; no process
      under `$BIN` (nor the generator) has `CONTROL_PLANE_DASHBOARD_PASSWORD=` in its environment (the
      supervisor took it out in `main()`, before any component started; its own exec-time block
      keeps it, as with the tokens); the supervisor's file `run/dashboard/dashboard.password`
      has mode 600.
   14. The lockout: ten password failures from one client key (the last `X-Forwarded-For`
      value, the one Railway's edge appends; here a made-up `203.0.113.<n>` that differs per
      run) answer 401; that client then gets 429 for a wrong password and for the right one
      alike (a correct guess cannot be told apart during the lockout), while `/healthz` and the
      right password from 127.0.0.1 still answer 200. Run last among the public checks; the
      made-up key keeps every other check unaffected.
   15. Resilience. `verify` takes the pid of the supervisor's child running
      `.work/native/bin/dashboard` (never a pattern kill), sends it SIGKILL, waits 12 s (the
      supervise loop ticks every 5 s) and requires: that pid is gone, the supervisor is the same
      process, `provider-helm` is the same process (it is the first real component a teardown
      would stop) and the API server answers `/readyz`.
   16. The restart. The supervisor has a child running `.work/native/bin/dashboard` again, with
      another pid than the killed one, and `GET /healthz` answers 200 with `ok`. Awaited up to
      40 s: the supervisor finds the death at its next 5 s tick and starts the server again at
      the first tick after the restart delay, which is 2 s here for a first death and doubles,
      up to an hour, each time the process dies again within ten minutes of its start. When the
      supervisor's log can be read, the wait is the delay it logged plus 20 s if that is longer
      (300 s at most); without the log, a third `verify` within ten minutes outgrows the 40 s,
      and `down` followed by `up` resets the delay.
   17. The server of check 16 is killed in turn (SIGKILL, by pid). A third one must answer
      `/healthz` with 200 `ok` within the same wait (the delay is now twice the first), and
      after that the supervisor is the same process and the API server answers `/readyz`.
   18. The generator's environment. `verify` finds the generator among the supervisor's children
      by its arguments (`dashboard-generator` and the plane's read-only
      `kubeconfig-dashboard`) and reads the names,
      never the values, of `/proc/<pid>/environ`, the block the process was started with:
      `PATH`, `HOME` and `KUBECTL` must be there, and nothing outside the supervisor's
      allow-list (those three, `XDG_RUNTIME_DIR`, `ADMIN_DASHBOARD_REQUEST_TIMEOUT`,
      `GOMEMLIMIT`). On a FAIL, stderr lists the names found.
   19. The generator is killed (SIGKILL to that bash process, so its TERM trap does not run and
      its `sleep` or its run in flight is orphaned). The kill is timed so that the supervisor
      has something to clear: `verify` waits, up to the interval plus 15 s (25 s here, polled
      five times a second), for the generator to start a new child, a run under `timeout` or the
      `sleep` after it, and kills the generator at once. A fresh `sleep` lasts the interval,
      twice the 5 s supervise tick; a fresh run is in a process group of its own, which is what
      the supervisor's session kill is for, though a short run can end before the tick. Which of
      the two was caught is not asserted; when no new child starts within the wait, the one the
      generator has is taken, and a generator with neither fails the check. Then, within the
      wait of check 16 (the generator has a delay of its own, 2 s at first), the supervisor must
      have another generator, with another pid, and at the moment that one is first seen
      (polled five times a second) the killed generator's session must be empty (`pgrep -s`,
      read once and not polled: the supervisor clears the session at the tick that finds the
      death and starts the next generator at a later one, so a process that is there with the
      successor was not cleared, and waiting longer would only let it end by itself). On a
      FAIL, stderr names the pids left. Checks 20 and 21 run only when this one passed.
   20. The page file becomes newer than a file `verify` creates once the new generator is
      running, and still has mode 600: the new generator rewrote it. Awaited up to three
      intervals plus 30 s (60 s here).
   21. Between two runs, nothing is left behind: no `.admin-dashboard.*` beside the page (the
      script's temporary page, the loop's output file) and no `admin-dashboard.*` in the
      generator's work directory (its last argument, where each run keeps its private
      directory). Polled for up to 30 s, since both exist while a run is in flight.

   The step leaves the server and the generator running; steps after this one use neither.

   Four more checks read the supervisor's own log lines: after check 1, that the last
   `dashboard:` line of the UP banner names `http://127.0.0.1:18096 (loopback;` and, with the
   public listener on, `and https://control-plane.test/ (password)`; after check
   15, that within 20 s the supervisor logged `WARNING: dashboard (pid <the killed pid>) exited
   with status <n> after <n>s. Only the admin dashboard is affected; the control plane keeps
   running`; after check 17, that the same WARNING for the second killed server names a restart
   delay twice the first one's and ends with `(CONTROL_PLANE_DASHBOARD=false turns the dashboard off)`;
   after check 19 (or its FAIL), that within 20 s the supervisor logged the WARNING for
   `dashboard-generator (pid <the killed pid>)` with `Restarting it in <n>s` and the same hint.
   When check 19 killed the generator with a `sleep` it had just started (which outlives the
   tick for certain), that last check also requires a line that was not in the log before the
   kill and matches `stopped <n> leftover process`, the supervisor's report of what its sweep
   stopped; with a run caught, or a child that was not fresh, the line is not asserted, and the
   check's name says which case it was.
   The supervisor logs to its stderr and keeps no log file, so `verify` reads
   `/proc/<supervisor pid>/fd/2`, which works only when `up` was started with stderr in a
   regular file (`hack/native-cluster.sh up >FILE 2>&1`, or the same through
   `hack/native-cluster-from-files.sh`). With stderr on a terminal or a pipe the four are one
   SKIP line that says so, and the step counts twenty-one checks.

   `down` finds what it stops by command line at the moment it runs, so a restarted server or
   generator is stopped like the first; it also stops a run of the script that a killed
   generator left behind, removes the generator's work directory under `/dev/shm`, and exits 1
   with the pids when something is still running after its KILL.

   Observed run: 256 PASS, 0 FAIL, 2 SKIP (2026-12-07, fake tokens, supervisor stderr in a file). What a run proves is the supervisor's wiring on this
   host, with the plane itself as the only target cluster: not the image (its `jq`, its copy of
   the script under `/usr/local/bin`), not the SSH port forward the page is reached through on
   Railway, and the restart only with the harness's 2 s delay, not the image's 60 s.
10. **Admin dashboard identity** (`dashboard_reader_probe`; seventeen check lines, or one SKIP
   line when the supervisor starts no dashboard: `CONTROL_PLANE_DASHBOARD` not `true` for
   `verify`, or no `jq` or GNU `timeout` on the host). The read-only identity the supervisor runs
   the generator as (`dashboard_rbac_apply` in `control-plane.sh`): the client certificate
   `dashboard-reader` (CN `control-plane-dashboard-reader`, O `control-plane:dashboard-readers`)
   in `.work/native/home/kubeconfig-dashboard`. Every permission is asked with that kubeconfig
   (`kubectl auth can-i`, a SelfSubjectAccessReview), not by impersonation from the admin
   kubeconfig, so the certificate and the group it carries are what is exercised. A "yes" must
   be exit status 0 and `yes` on stdout; a "no" exit status 1 and `no` on stdout (optionally
   followed by ` - <reason>`), so an error cannot pass as a "no". After step 9, so the generator
   checked last is the one the supervisor restarted there.
   1. The ClusterRole `control-plane-dashboard-reader` has exactly two rules, `get` and `list`
      on `kubernetesclusters` and `workloads` (`platform.railway.crossplane.io`) and `get` on
      `providerconfigs` (`kubernetes.m.crossplane.io`), and the ClusterRoleBinding of the same
      name gives it to one subject, the Group `control-plane:dashboard-readers`.
   2. The kubeconfig has mode 600, its server is `https://127.0.0.1:16443`
      (`CONTROL_PLANE_APISERVER_PORT`), and `kubectl auth whoami` with it answers user
      `control-plane-dashboard-reader`, in the Group `control-plane:dashboard-readers` and not in
      `system:masters`. On a FAIL, stderr points at the supervisor's UP banner and its WARNING
      lines.
   3. to 5. `can-i` answers yes: `list kubernetesclusters.platform.railway.crossplane.io -A`,
      `list workloads.platform.railway.crossplane.io -A`,
      `get providerconfigs.kubernetes.m.crossplane.io -n workload-probe`.
   6. to 15. `can-i` answers no: `create`, `delete` and `patch` on
      `workloads.platform.railway.crossplane.io -n workload-probe`; `create
      kubernetesclusters.platform.railway.crossplane.io -n workload-probe`; `list secrets -A`;
      `get secrets -n crossplane-system` and, by name, `get secret/railway-creds` and `get
      secret/digitalocean-creds` there (the namespace the supervisor writes the provider token
      Secrets to, `CONTROL_PLANE_CROSSPLANE_NAMESPACE`); `get secret/hermes-probe-env -n
      workload-probe` (step 8's `Role` names `local-kubeconfig` alone); `create
      clusterrolebindings`.
   16. A real write: `kubectl annotate` of the Workload `probe-manifests` with that kubeconfig
      must fail with `(Forbidden)` from the API server, and the annotation must not be on the XR
      afterwards (read with the admin kubeconfig, so a missing XR fails).
   17. The supervisor's generator (found as in step 9, check 18) has
      `.work/native/home/kubeconfig-dashboard` as its sixth argument and
      `.work/native/home/kubeconfig` as none, and no process is a generator, or a run of the
      script for the served page, with `--kubeconfig .work/native/home/kubeconfig`. Awaited up to
      60 s.

   Run on the harness on 2026-12-09: 285 PASS, 0 FAIL, 2 SKIP, before the review fix round. The
   `KubernetesCluster` probe checks the per-cluster half of the same identity (the composed `Role`
   and `RoleBinding`; `hack/fixtures/kubernetescluster/README.md`, step 3, and the namespace
   guard, step 7).
11. **Teardown.** Deletes the six remaining XRs (`probe-manifests`, `probe-hermes`,
   `probe-hermes-bundle`, `probe-openclaw`, `probe-openclaw-min`, `probe-helm`; the delete of
   `probe-helm` is repeated here, it was first asked for in step 5) and waits up to 300 s, for
   those six and for `probe-hostpath`, deleted in step 2: no Object or Release labelled with any of
   the seven composite names, none of the seven XRs, and none of their seven target namespaces
   (`workload-target`, `workload-hermes`, `workload-hermes-bundle`, `workload-openclaw`,
   `workload-openclaw-min`, `workload-helm`, `workload-hostpath`; the plane's namespace controller
   runs, so they do go). The publish XRs are not in this set: step 7
   deletes them (with the fallback above). No finalizer fallback here: this step is the proof that
   deletion cascades by itself. Only after a FAIL of that check does the probe finish the cleanup
   with the finalizer fallback, and then `workload-probe` is deleted with `--wait=false`. Deleting
   the namespace under composed resources that are still there takes `local` away from them and
   leaves the namespace `Terminating`; setup step 2 therefore first clears a `workload-probe` it
   finds `Terminating` (finalizers stripped from everything the probe puts there, 120 s).

With `CONTROL_PLANE_FUNCTIONS` set empty the whole probe is one SKIP line, like the other Composition probes.

## Opt-in path (`VERIFY_LIVE_HELM=1`, talks to the internet)

```sh
VERIFY_LIVE_HELM=1 hack/native-cluster.sh verify
```

provider-helm pulls `ingress-nginx` from `https://kubernetes.github.io/ingress-nginx` and installs it
onto the plane (no Pod runs; the chart's Deployment stays unavailable). Even in the default path the
Release exists for the seconds between the render check and the delete, and provider-helm may have
begun pulling or installing in that window; the delete uninstalls whatever was installed, and the
teardown check waits for the Release to be gone. The chart's admission webhook is turned off in the
fixture's values because it would install a `ValidatingWebhookConfiguration` for `Ingress` objects
with no backend to answer it, and a leftover of it would block the hermes preset's Ingress on the
next run.

## The fake-token gate

The publish round trip leaves the plane: its `Variable` is reconciled against the real Railway API,
like the `kubernetescluster` probe reaches DigitalOcean. With the documented fake `RAILWAY_TOKEN`
(`fake_token-for-b4-test`) the API refuses the token before any write, so nothing is created, and
that refusal is one of the assertions. With any other token the same fixtures would be a write
attempt against a real account. `verify` therefore runs the round trip only when both hold:

- `verify` itself was given `RAILWAY_TOKEN` and it is the fake value (through
  `hack/native-cluster-from-files.sh`, never on a command line);
- the plane's `railway-creds` Secret, which is what the provider uses, holds exactly
  `{"token":"<that value>"}`.

What was run: on 2026-12-04, with the documented fake tokens given to both `up` and `verify`, steps
6 and 7 (numbered 5 and 6 on that day, before the openclaw step) passed in full on the final tree
(187 PASS, 0 FAIL, 2 SKIP for the whole of `verify`),
including the `<readable>-<hash>` names, the `status.publishedValue` checks and the hand edit of
the frozen Secret. Without the token variables step 6 passes and step 7 prints its SKIP line.

On 2026-12-05 the openclaw step, with the checks added after the run on a real cluster, passed on a
plane booted with the fake tokens: 228 PASS, 0 FAIL, 2 SKIP for the whole of `verify` (the two
skips are the opt-in live round trips). The preset also ran on a real DOKS cluster on 2026-12-05;
what that run showed is under
[What is proven for openclaw](../../../docs/platform/workload.md#what-is-proven-for-openclaw).

Both comparisons are made inside the shell, so the value is never an argument of a process.
Otherwise the round trip is one SKIP line that says which condition failed; the admission cases of
step 6 are dry runs and run regardless. A live proof is a separate future step: a real workspace
token, a `RailwayPublishTarget` with the `serviceId` and `environmentId` of a throwaway Railway
service, and a look at Railway to confirm that the variable appears with the `https://` endpoint as
its value and that removing `spec.publish` deletes it.

## What this proves and what it cannot

Proven: the XRD admits and refuses what its CEL rules say; the Composition renders every preset's
objects with the right names, namespaces, image and wiring, labels the target namespace for Pod
Security Admission `baseline` and gives the Hermes Pod template no ServiceAccount token and a
container that cannot escalate privileges and holds only the five capabilities listed in step 3;
provider-kubernetes applies them (and copies the Secret
through `references.patchesFrom`) through a namespaced `ProviderConfig`; provider-helm receives a
well-formed Release; the Hermes container requests `resources.cpu` and is limited to
`resources.cpuLimit` when the Workload sets one, and to `resources.cpu` when it does not; status
fields are published (`status.endpoint` as `http://<host>` when `host`
is set without `tlsSecretName`, hermes only); deletion cascades.

For the hermes context bundle (by the runs named in step 3): the API server refuses a
`contextBundle` with a `secretRef` (for a client that asks for strict field validation, as kubectl
does by default; for another the field is dropped), one without a `url`, and a `url` that is
`http://`, has a query string or has user info (one value each; the rest of the pattern is not
tried). It refuses the six hosts listed there that are no public DNS name, and `kube-system` as
the target namespace; a Workload named `default` is refused by the layer its line names. The pod
gets a ServiceAccount of its own, without the automatic token, and one projected token for the
origin of the `url`, which only the init container mounts; no Secret for the bundle exists on the
plane or in the target namespace; a token the cluster signs for that ServiceAccount with that
audience verifies against the issuer and the public keys `hack/cluster-identity-keys.sh` prints,
and one for another audience does not. The copy of the env Secret lands, base64, in the spec of the
one Object that makes it (`<name>-secret`, written there by provider-kubernetes) and in no other
composed Object's spec; that Object is encrypted at rest in etcd with every other resource type and
does not repeat the values in its status, and it can be read through the API only by an identity
that may read Objects, which neither the applier nor the dashboard's read-only identity is. The
bundle's URL reaches the init container as a plain value, equal to the Workload's field.

The init container's script, as rendered, fetches the four files with the token it reads from the
file, again for every attempt; sends no request when that file is missing, empty, oversized or
holds a line break; writes the files with the marker (a timestamp and the sha256 of the URL);
writes nothing when a file fails on a first boot; keeps the earlier files when a later fetch from
the same URL fails; does not keep them, and deletes nothing, when the failing fetch is from another
URL; on an HTTP 403 makes no second attempt, exits 1 with its refusal line and changes nothing on
the volume, over earlier files of the same URL as on a first boot, and for the third file as for
the first; given a state directory, records that refusal in an empty file there, then exits 1
on a 404 over files it would otherwise keep, and removes the file after a fetch that succeeds;
does not follow a redirect; refuses an `http://` URL without a request; and never prints the
token. With a symbolic link planted as `context`, as `SOUL.md` or as the temporary name of
`SOUL.md`, it changes nothing outside the home: it refuses to write in the first two cases and
replaces the planted name in the third. In the `SOUL.md` case the script exits 0 on the kept files,
so the agent would start with a `SOUL.md` that is its own link, not the bundle's file. All of this
is the host's `python3` running the script as the user who runs `verify`, against a stub on
loopback: not the image's Python, not root in a container with `CHOWN` and `DAC_OVERRIDE` (the
chown to uid 10000 runs only if `verify` itself is root, and a root process is what the link
refusals are for), not a volume the agent has used, and not a real bundle server.

Not exercised for the context bundle: the kubelet's part (the projected volume in a running pod,
the file's mode and owner as the init container sees them, the replacement of the token before it
expires: the file in the runs is an ordinary one, and the stub replaces it), the script with a
token the plane signed (the stub compares with a fake literal; the real token is checked apart from
the script), a token bound to a pod, an expired token, the issuer and keys of a DOKS cluster or of
any cluster but the plane, an EC signing key, a bundle `url` with a port once admitted (the audience
rendered with one), a `kube-` namespace other than `kube-system`, the template's own
refusals behind the XRD's rules (a Workload whose name starts with `kube-` and that sets no
`targetNamespace` among them), the script as root (so the chown path and the two capabilities), a
body over 1 MiB, the socket timeout as distinct from the 30 s deadline (which runs only with
`VERIFY_SLOW_CONTEXT_BUNDLE=1`), a missing or empty `HERMES_HOME` or `HERMES_CONTEXT_BUNDLE_URL`,
an identity token with a bad character other than a line break, the script's own refusal of a URL
with a query string or a fragment (admission refuses the query string; the script is not handed
one), a rejected URL over an existing marker, a marker that is itself a symbolic link or has no
`url-sha256:` line, a link planted as one of the three `context/` files or as the marker, a 403
after a failed attempt at the same file, a 403 over a marker of another URL, the remembered
refusal over any later failure but a 404 (a 5xx, a timeout, an identity file that cannot be
read) or on an empty home, a state directory that cannot be written (the line `the refusal could
not be recorded for later tries in this pod`) or a record that cannot be removed, a
`HERMES_CONTEXT_BUNDLE_STATE_DIR` that is set and is not a directory, a link planted as
`refused-by-server`, the `emptyDir` itself (that the kubelet keeps it across a restart of the
init container and removes it with the pod: the runs use an ordinary directory), what the
kubelet does with the init container's exit 1 (the restart back-off, the agent container not
starting), any run in a pod, and whether Hermes reads the files.

For the sign-in proxy (`spec.access`; by the lines of step 3 that passed, see "What was run"
there): what the API server refuses, what the Composition renders for one full and one minimal
block, that a Workload without the block gets none of it, that a claim name with a dot stops the
Workload with the template's message, and that taking the block out takes its objects and
containers out. Of the rendering in particular: that the container that runs Hermes's own
command, `access-setup`, mounts neither volume of the secrets and is given neither of their
directories, and that the container that writes them, `access-secrets`, mounts no `data`. Of
the `access-secrets` script: that it writes a token, a `bearer` file made of that token and a
cookie secret of the length the proxy takes, new ones at every run, that it prints none of
them, and that it refuses a directory variable unset or a directory missing without writing a
file. Of the `access-setup` script: that it takes a marker of the right digest for "set" and
calls nothing, the marker it wrote itself included; that on an empty volume it copies
`config.yaml` from the example it is pointed at, calls the program it is pointed at three times
as `config set <key> <value>`, with the three wanted values, in order and once each, with
`HERMES_HOME` and `HOME` the volume, and then writes the marker; that a changed address, and a
changed agent image, each make the three calls again and change the marker; that a call that
exits non-zero ends the set-up with exit 1 and no marker; and that it refuses the image's name
unset, and either path of the image unset or relative, before it touches the volume. All of
this is the scripts run by the harness's user, not root, the first with a stand-in that records
its calls: it shows what the script asks of `hermes`, not what Hermes does with it.

Not proven for the sign-in proxy, because no Pod runs on the plane: the proxy itself (that
oauth2-proxy v7.15.6 starts with these arguments and this alpha configuration, accepts an empty
client-secret file, binds 4180, answers `/ping`); a sign-in, a callback, a session cookie, a
refresh or its refusal, a required claim let in or kept out, a public path reached without a
sign-in and every other path not, the cookie under its `__Host-` name and with `SameSite=Lax`;
the `Authorization` header reaching the Webapp and the Webapp accepting the token of
`HERMES_DASHBOARD_SESSION_TOKEN=file:...`; that nothing reaches port 9120 or 8642 around the
proxy; websockets; the Ingress on a real controller and its certificate; the two init
containers under a kubelet (`access-setup` as root with its four capabilities, the chown to uid
10000 and the `setuid` to run `hermes`; `access-secrets` as root with no capability and a
read-only root filesystem writing into the two in-memory `emptyDir`s, and the agent and the
proxy reading the files it left with mode 444; that a failed `access-setup` keeps
`access-secrets` from running; a restart of either container; the image's `python3`; the
image's two files at the paths the Composition names); the real `hermes config set` (that the
three keys exist in Hermes v0.23.4, that the calls write `config.yaml`, how long they take and
the 300 s cut-off); and the root path of `access-setup`, which no host run takes (the change of
owner of the volume's top directory, of `config.yaml` and of the marker, and the `hermes` call
as uid and gid 10000). Not exercised either: `proxyImage`, `ingressClassName` or `port` set by hand, a `maxLifetime` or a
two-unit `refreshInterval` in a rendering (each is in a dry run only), more than three public
paths or one with other regex characters than a dot, a `requiredClaims` value with a space, a
claim name refused for its length or for a slash, an issuer with a path or a port, a change of
host, of claim or of agent image on an existing Workload (the checksum annotation is compared
for one configuration, not shown to change), `spec.access` beside `spec.publish` or
`spec.hermes.host`, and the block on a real cluster.

For the hermes container's CPU: one Workload with `resources.cpu` and a larger
`resources.cpuLimit`, and one with neither, as rendered Deployments. Not exercised: a `cpuLimit`
beside the default `cpu`, an empty `cpuLimit`, one below `cpu` (the target cluster's API is expected
to refuse a limit under the request, not run; nothing on the plane's side is shown to), and what a node does with
the limit, since no Pod runs.

For the openclaw preset: the API server refuses the seven malformed creates of step 4 (among them a
`host` without `trustedProxies` and an empty `image`), the three updates that change, remove or add
`host` on an existing Workload and the one that changes `trustedProxies`; the seven objects are
rendered and applied with the names, the image the XRD defaults to, the single-replica `Recreate`
Deployment, the uid-1000, read-only-root, drop-`ALL` security context on both the `gateway` and the
`init-config` container, the state volume mounted whole in `init-config` and by its `home` child in
`gateway`, an init script that makes that child with mode 0700 and seeds into it, the copied env
Secret taken with `envFrom`, the default resources, the seeded `openclaw.json` (bind, port, auth
mode, the one allowed origin, the trusted proxies) and the Ingress with TLS and the two timeout
annotations; `status.endpoint` is `https://<host>` when `host` and `tlsSecretName`
are set; without `host`, six objects and no Ingress, the in-cluster Service URL as
`status.endpoint`, no allowed origin and no trusted proxy in `openclaw.json`, and a
`resources.memory` used as both
request and limit beside the default CPU. For publishing, behind the gate: the API server
refuses the ten malformed cases (these on any plane); a Workload publishes only through a target
that exists and lists its namespace and its variable, and says why not in `status.publish`
otherwise; the pair is named from the target, the variable and the hash of both; the published
value comes from the spec and not from `status.endpoint`, and `status.publishedValue` records it;
the composed `Variable` carries the target's IDs and is refused by the real Railway API (fake
token); a revoked grant freezes the pair, a hand edit of the frozen Secret is put back from
`status.publishedValue`, and a re-grant resumes updates; a second writer of the same variable in
the namespace is refused; and removing `spec.publish` deletes the pair and empties the status
fields.

The publish probe proves what the Composition derives, not a Railway write: the targets' UUIDs name
no service, so the only API outcome is the fake token's refusal, and "frozen" and "deleted" are
statements about the composed `Variable` on the plane, not about a variable in Railway. Two verdicts
are not asserted because they cannot be held still from outside: `pending: target not fetched yet`
lasts part of one reconcile, and `pending: ingress not ready` ends as soon as provider-kubernetes
has created the Ingress. For the same reason the reason `Pending` over a retained pair is not
asserted, only `Retained`. The freeze is proven for a namespace removed from the target, not for a
deleted target or a removed variable name, which take the same branch of the template. Not
exercised either: the verdict suffix `; its Secret could not be restored` and a readable part long
enough to be cut at 228 characters (the probe's is 36). A target
edit reaches a Workload on its next reconcile poll, which the 120 s waits allow for; the probe does
not measure that delay.

PSA `baseline` on the target namespace is the guardrail the target cluster enforces on whatever a
`Workload` applies; the template's `fail` on a `hostPath` volume is an early error for one pattern,
not the enforcement. On the plane the Hermes ReplicaSet's Pods are admitted (they pass `baseline`)
and then stay `Pending` for want of a node; the probe asserts the label the Composition wrote, not
a refusal, which is a question for a real cluster.

Not proven here: no Pod ever runs on the plane (no kubelet, no scheduler), so the Hermes Deployment
never becomes available, its Object stays `Ready=False`, the `probe-hermes` Workload never reaches
`Ready`, and the PVC stays `Pending` (no provisioner). Whether Hermes itself starts with these env
vars is a question for a real cluster (a `KubernetesCluster` on DigitalOcean), not for this probe.
The same holds for `probe-openclaw`: its Deployment never becomes available and the Workload never
reaches `Ready`, so nothing here shows that the Gateway starts (the init container's seeding, uid
1000 on a read-only root, `busybox:1.38` running its script under the init container's security
context, the mode and owner the `home` directory really gets on a volume, the pinned image being
pullable), that its probes pass, that the Control UI opens through the Ingress from the allowed
origin, that the Gateway accepts a request from a listed proxy and refuses one from another, or
that the two nginx annotations are what a WebSocket needs. Those are questions for a real
cluster; what the run on DOKS of 2026-12-05 answered is under
[What is proven for openclaw](../../../docs/platform/workload.md#what-is-proven-for-openclaw).
Not exercised for openclaw either: an explicit non-empty `image`, `resources.cpu`, `volumeSize`,
`storageClassName` or `ingressClassName`, the PVC's fields, the container's command, env and
probes, its mounts other than the state volume and `/tmp`, the init container's script beyond
the three fixed strings of step 4, a `tlsSecretName` or a `trustedProxies` without `host`
(admitted and ignored), a `trustedProxies` list with more than one item, the list's own bounds
(an empty list, more than eight items, a duplicate, an item that is not an address or a CIDR),
and the three `fail` guards of the template (an empty `image`; a `host` without `tlsSecretName`;
a `host` without `trustedProxies`), which the schema and the CEL rules keep out of reach. The
host and trustedProxies rules are shown by dry-run updates only: no real update was attempted,
and whether a delete and re-create with another host behaves is a question for a real cluster.
A real Railway variable being written with the endpoint, and the target service redeploying on a
change, is the future live-proof step above.

Validate structurally with:

```sh
.work/native/bin/kubectl --kubeconfig .work/native/home/kubeconfig apply --dry-run=server -f hack/fixtures/workload/providerconfig-local.yaml -f hack/fixtures/workload/secret-hermes-env.yaml -f hack/fixtures/workload/workload-manifests.yaml -f hack/fixtures/workload/workload-hermes.yaml -f hack/fixtures/workload/workload-hermes-bundle.yaml -f hack/fixtures/workload/workload-hermes-access.yaml -f hack/fixtures/workload/workload-hermes-access-min.yaml -f hack/fixtures/workload/secret-openclaw-env.yaml -f hack/fixtures/workload/workload-openclaw.yaml -f hack/fixtures/workload/workload-openclaw-min.yaml -f hack/fixtures/workload/workload-publish.yaml -f hack/fixtures/workload/workload-helm.yaml -f hack/fixtures/workload/railwaypublishtarget.yaml -f hack/fixtures/workload/railwaypublishtarget-closed.yaml   # needs a running plane; the two negative fixtures are meant to be refused
```
