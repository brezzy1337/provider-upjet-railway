# workload fixtures

Harness fixtures for `hack/native-cluster.sh verify` (Phase 3, item 3: the `Workload` API with
presets; item 4: `spec.publish.railway`). Like `hack/fixtures/kubernetescluster/`, this directory
holds no XRD: the XRD `workloads.platform.railway.crossplane.io` and its Composition
`workload-presets` are the product API under `cluster/compositions/workload/`, which the supervisor
applies at boot. Nothing in `cluster/images/control-plane/` reads this directory, and nothing here
belongs on a plane that users apply Workloads to (see the `local` ProviderConfig below).

| File                              | What it is                                                                                                                                                        |
|-----------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `providerconfig-local.yaml`       | Two namespaced `ProviderConfig`s named `local` in `workload-probe`, `kubernetes.m.crossplane.io/v1alpha1` and `helm.m.crossplane.io/v1beta1`, `credentials.source: Secret` -> `local-kubeconfig`/`kubeconfig` in the same namespace. |
| `secret-hermes-env.yaml`          | Secret `hermes-probe-env` in `workload-probe` with two **fake** keys (`API_SERVER_KEY`, `ANTHROPIC_API_KEY`); the hermes preset copies it.                           |
| `workload-manifests.yaml`         | `Workload` `probe-manifests`, `preset: manifests`, `targetNamespace: workload-target`, one `v1 ConfigMap` `probe-cm` whose `metadata.namespace` is deliberately wrong. |
| `workload-manifests-denied.yaml`  | Negative: `manifests.items` with a `v1 Namespace` and no `allowClusterScoped: true`. Dry-run only; the XRD's CEL rule must refuse it.                               |
| `workload-manifests-hostpath.yaml`| Negative: `Workload` `probe-hostpath` with a `v1 Pod` mounting a `hostPath` volume. Applied for real; the template must `fail` and apply nothing.                  |
| `workload-hermes.yaml`            | `Workload` `probe-hermes`, `preset: hermes`, `targetNamespace: workload-hermes`, `secretRef hermes-probe-env`, `host hermes.probe.invalid`.                          |
| `workload-publish.yaml`           | `Workload` `probe-publish`, `preset: hermes`, `targetNamespace: workload-publish`, `host hermes.probe.invalid`, `tlsSecretName probe-tls`, `spec.publish.railway` with **fake UUID** service and environment IDs. |
| `workload-helm.yaml`              | `Workload` `probe-helm`, `preset: helm`, `targetNamespace: workload-helm`, chart `ingress-nginx` `4.13.0` from `https://kubernetes.github.io/ingress-nginx`, `controller.replicaCount 1`, `controller.admissionWebhooks.enabled false`. |

Every XR carries `clusterRef.name: local` and selects the Composition through the XRD's
`defaultCompositionRef` (`workload-presets`).

## The `local` ProviderConfig: pointing the providers at the plane itself

A `Workload`'s composed `Object`s (provider-kubernetes) and `Release`s (provider-helm) reference
`providerConfigRef: {kind: ProviderConfig, name: <spec.clusterRef.name>}` in the XR's namespace.
On the nodeless plane both providers can target the plane's **own** API server: with `local`
resolving to the plane's internal kubeconfig, a `Workload` with `clusterRef.name: local` has its
Objects applied onto the plane, which proves the whole chain (XRD, Composition, functions,
provider-kubernetes, provider-helm wiring) without any cloud. Nothing leaves the API server for
the `manifests` and `hermes` presets.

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
the plane, so nothing reads them, and `verify` compares only the **key lists** of the source and
copied Secrets (a go-template over `.data` that prints key names), never a value. Do not replace
them with real keys.

`workload-publish.yaml` holds `serviceId: 00000000-0000-4000-8000-000000000001` and
`environmentId: 00000000-0000-4000-8000-000000000002`. They are **fake UUIDs**, shape-valid so the
XRD's UUID pattern admits them, and they name no Railway service. The composed `Variable` is
reconciled against the **real** Railway API with whatever `RAILWAY_TOKEN` `up` was given: with the
documented fake token the API refuses it before any write, which is what `verify` asserts. Do not
point this fixture at a real service or environment.

## What `verify` does with it (`workload_probe`)

Setup (a failure at any step ends the probe instead of cascading):

1. Waits for the XRD `workloads.platform.railway.crossplane.io` to be `Established` and for the
   CompositionRevision of `workload-presets` to report `ValidPipeline=True`.
2. Creates `workload-probe`, builds `local-kubeconfig` as above, applies `providerconfig-local.yaml`
   and `secret-hermes-env.yaml`.
3. Removes leftovers of an interrupted run: the five XRs (`probe-manifests`, `probe-hermes`,
   `probe-helm`, `probe-hostpath`, `probe-publish`), their composed Objects, Releases, endpoint
   Secret and Variable (finalizers stripped after 60 s if any remain) and the target namespaces
   `workload-target`, `workload-hermes`, `workload-helm`, `workload-hostpath`, `workload-publish`
   (deleted by hand in this setup path only), waiting up to 120 s for all of it to be gone.

Checks, in order (composed resources are found by the label `crossplane.io/composite=<xr>` and
told apart by the **annotation** `crossplane.io/composition-resource-name`, which Crossplane sets
from the function's `gotemplating.fn.crossplane.io/composition-resource-name`):

1. **manifests preset.** Applies `workload-manifests.yaml`; waits (120 s each) for Objects
   `namespace` and `manifest-0`; for `kubectl -n workload-target get configmap probe-cm` to show
   `data.hello: world` (so the Composition overwrote `should-be-overwritten`); for the XR to be
   `Ready=True`; and for `status.targetNamespace workload-target`, `status.providerConfig local`
   and `status.objects 2` (an integer: the namespace plus one per item).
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
   container `securityContext.allowPrivilegeEscalation: false`; for the key list of
   `workload-hermes/probe-hermes-env` to equal that of `workload-probe/hermes-probe-env`; for the
   `deployment` Object to be `Synced=True` and `Ready=False` (its readiness follows the
   Deployment's `Available` condition, which cannot be `True` without nodes); and for
   `status.endpoint` to be `http://hermes.probe.invalid` (the fixture sets `host` and no
   `tlsSecretName`, so the Ingress serves plain HTTP and the endpoint says so).
4. **helm preset.** Applies `workload-helm.yaml` and reads the composed Release's spec:
   `chart.name ingress-nginx`, `chart.version 4.13.0`, `chart.repository
   https://kubernetes.github.io/ingress-nginx`, `namespace workload-helm`, `providerConfigRef
   ProviderConfig/local`. Without `VERIFY_LIVE_HELM=1` the install is one SKIP line and the XR is
   deleted at once; with it, the Release must reach `Ready=True` within 300 s and, after the XR is
   deleted, be gone within 180 s.
5. **publish.railway.** Two dry runs first, derived from admitted fixtures and refused by the XRD's
   CEL rule (an admitted apply is the failure): `workload-publish.yaml` with its `tlsSecretName`
   line removed (hermes + host + publish) must mention `publish` or `tls` in the refusal, and
   `workload-manifests.yaml` with a `publish` block appended (manifests + publish) must mention
   `publish`, `hermes`, `preset` or `tls`. Then applies `workload-publish.yaml` and waits 120 s for
   its six hermes Objects, and 60 s for `status.publishedVariable` to be `PROBE_PUBLISH_ENDPOINT`
   (the name it will publish). The Composition renders the two publish resources only once the
   `status.endpoint` it observed is a non-empty `https://` URL, but it also writes that status from
   the spec in the same pass and Crossplane re-reconciles on the status write, so the empty-endpoint
   state lasts exactly one reconcile and is not sampled from outside; the Composition's offline
   render test covers that gate. The probe patches `https://hermes.probe.invalid` into the XR's
   status subresource (what a real cluster reports for host + `tlsSecretName`; nothing reads the TLS
   Secret) and waits 90 s for the Composed Secret `probe-publish-endpoint` (`data.value`
   base64-decoded; the API server stores `stringData` as `data`) and Variable
   `probe-publish-endpoint-var` with `forProvider.name PROBE_PUBLISH_ENDPOINT`, `valueSecretRef
   {name: probe-publish-endpoint, key: value}` and the two fake UUIDs. It then waits 180 s for the
   Variable's `Synced=False` with an authorization message (the real Railway API refusing the fake
   token; a Terraform init or mirror failure is a FAIL and the message is printed). It finally
   deletes the XR and requires the endpoint Secret, the Variable, the composed Objects and
   `workload-publish` to be gone, stripping the Variable's finalizer after 60 s (its provider cannot
   reach the API, so a deletion request can sit on it forever).
6. **Teardown.** Deletes the remaining four XRs and waits up to 180 s for: no Object or Release
   labelled with any of their four composite names, no XR, and none of their four target namespaces
   (the plane's namespace controller runs, so they do go). `probe-publish` is not in this set: step 5
   deletes it (with the fallback above). No finalizer fallback here: this step is the proof that
   deletion cascades by itself. Then `workload-probe` is deleted with `--wait=false`.

With `CP_FUNCTIONS` set empty the whole probe is one SKIP line, like the other Composition probes.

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

The publish probe is **not** opt-in: its `Variable` reconcile reaches the real Railway API on every
`verify`, like the `kubernetescluster` probe reaches DigitalOcean. With the documented fake
`RAILWAY_TOKEN` the API refuses the token before any write, so nothing is created; that refusal is
the assertion (`Synced=False`, an authorization message), so the probe needs the fake token, not a
real one. With a real token the fake UUIDs would name no service and the reconcile would fail
differently (the check would FAIL). A live proof is a separate future step: run `verify` (or a
one-off `Variable`) with a real workspace token, a real `serviceId` and `environmentId` from a
throwaway Railway service, and confirm the variable appears with the `https://` endpoint as its
value and that deleting the `Workload` removes it.

## What this proves and what it cannot

Proven: the XRD admits and refuses what its CEL rules say; the Composition renders every preset's
objects with the right names, namespaces, image and wiring, labels the target namespace for Pod
Security Admission `baseline` and gives the Hermes Pod template no ServiceAccount token and a
container that cannot escalate privileges; provider-kubernetes applies them (and copies the Secret
through `references.patchesFrom`) through a namespaced `ProviderConfig`; provider-helm receives a
well-formed Release; status fields are published (`status.endpoint` as `http://<host>` when `host`
is set without `tlsSecretName`, `status.publishedVariable` as the variable name); once the endpoint
is known, the publish Secret holds it and the composed Railway `Variable` points at that Secret with
the fake UUIDs and is refused by the real Railway API (fake token); deletion cascades.

The publish probe proves what the Composition derives, not a Railway write: the fixture's UUIDs name
no service, so the only API outcome is the fake token's refusal. It asserts the rendered Secret and
Variable, not the transition that produces them: the Composition opens the publish gate only on a
non-empty `https://` endpoint it observed, but it seeds that status from the spec in the same pass,
so the empty-endpoint state lasts one reconcile and cannot be sampled from outside. The two-pass
gate is covered by the Composition's offline render test (`cluster/compositions/workload/README.md`),
not here.

PSA `baseline` on the target namespace is the guardrail the target cluster enforces on whatever a
`Workload` applies; the template's `fail` on a `hostPath` volume is an early error for one pattern,
not the enforcement. On the plane the Hermes ReplicaSet's Pods are admitted (they pass `baseline`)
and then stay `Pending` for want of a node; the probe asserts the label the Composition wrote, not
a refusal, which is a question for a real cluster.

Not proven here: no Pod ever runs on the plane (no kubelet, no scheduler), so the Hermes Deployment
never becomes available, its Object stays `Ready=False`, the `probe-hermes` Workload never reaches
`Ready`, and the PVC stays `Pending` (no provisioner). Whether Hermes itself starts with these env
vars is a question for a real cluster (a `KubernetesCluster` on DigitalOcean), not for this probe.
A real Railway variable being written with the endpoint, and the target service redeploying on a
change, is the future live-proof step above.

Validate structurally with:

```sh
.work/native/bin/kubectl --kubeconfig .work/native/home/kubeconfig apply --dry-run=server -f hack/fixtures/workload/providerconfig-local.yaml -f hack/fixtures/workload/secret-hermes-env.yaml -f hack/fixtures/workload/workload-manifests.yaml -f hack/fixtures/workload/workload-hermes.yaml -f hack/fixtures/workload/workload-publish.yaml -f hack/fixtures/workload/workload-helm.yaml   # needs a running plane; the two negative fixtures are meant to be refused
```
