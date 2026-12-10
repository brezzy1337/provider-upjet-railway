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
| `workload-hermes.yaml`             | `Workload` `probe-hermes`, `preset: hermes`, `targetNamespace: workload-hermes`, `secretRef hermes-probe-env`, `host hermes.probe.invalid`. |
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
the plane, so nothing reads them, and `verify` compares only the **key lists** of the source and
copied Secrets (a go-template over `.data` that prints key names), never a value. Do not replace
them with real keys.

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
with its list on that one line; for the minimal openclaw fixture the `openclaw:` line). A case
that cannot be derived because a layout changed is a FAIL that says so, never a silent pass. The
openclaw cases that take a line away to show a rule replace it with a comment line instead of
deleting it, so the derivation can be checked on the result. After a FAIL of a derived case
`verify` repeats the dry run and prints the API server's answer on one line, so the output says
whether the case was admitted or refused for another reason.

## What `verify` does with it (`workload_probe`)

Setup (a failure at any step ends the probe instead of cascading):

1. Waits for the XRD `workloads.platform.railway.crossplane.io` to be `Established` and for the
   CompositionRevision of `workload-presets` to report `ValidPipeline=True`. Then waits up to 60 s
   for the generated CRD of the same name to list, for `v1alpha1`, exactly the printer columns
   `PRESET CLUSTER ENDPOINT TARGET-NAMESPACE OBJECTS PUBLISH` (declared by the XRD) followed by
   `SYNCED READY COMPOSITION COMPOSITIONREVISION AGE` (the five Crossplane appends;
   `COMPOSITIONREVISION` is priority 1, so it shows with `-o wide` only), in that order. A mismatch
   is one FAIL and does not end the probe; the `kubectl get` table check of the manifests preset
   (check 1 below) is then not run (no SKIP line, nothing counted: the CRD FAIL already reports
   the cause). The exact list is tied to the Crossplane pin (`CROSSPLANE_VERSION` in the
   `Makefile`).
2. Creates `workload-probe`, builds `local-kubeconfig` as above, applies `providerconfig-local.yaml`
   `secret-hermes-env.yaml` and `secret-openclaw-env.yaml`.
3. Removes leftovers of an interrupted run: the eight XRs (`probe-manifests`, `probe-hermes`,
   `probe-openclaw`, `probe-openclaw-min`, `probe-helm`, `probe-hostpath`, `probe-publish`,
   `probe-publish-second`), their composed Objects, Releases, publish Secret and Variable (found by
   the label `crossplane.io/composite`; finalizers stripped after 60 s if any remain) and the eight
   target namespaces `workload-target`, `workload-hermes`, `workload-openclaw`,
   `workload-openclaw-min`, `workload-helm`, `workload-hostpath`, `workload-publish`,
   `workload-publish-second` (deleted by hand in this setup path only), waiting up to 120 s for all
   of it to be gone; then the cluster-scoped targets `probe-website` and `probe-closed`.

Checks, in order (composed resources are found by the label `crossplane.io/composite=<xr>` and
told apart by the **annotation** `crossplane.io/composition-resource-name`, which Crossplane sets
from the function's `gotemplating.fn.crossplane.io/composition-resource-name`):

1. **manifests preset.** Applies `workload-manifests.yaml`; waits (120 s each) for Objects
   `namespace` and `manifest-0`; for `kubectl -n workload-target get configmap probe-cm` to show
   `data.hello: world` (so the Composition overwrote `should-be-overwritten`); for the XR to be
   `Ready=True`; and for `status.targetNamespace workload-target`, `status.providerConfig local`
   and `status.objects 2` (an integer: the namespace plus one per item); then, only when the
   CRD column-list check of setup step 1 passed, `kubectl get` on the XR (default output) must print a table whose header starts `NAME PRESET CLUSTER ENDPOINT` and
   whose row starts `probe-manifests manifests local` (compared no further: `ENDPOINT` is empty
   for this preset).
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
   `drop: [ALL]` alone it crash-looped on the live cluster of 2026-12-05); for the key list of
   `workload-hermes/probe-hermes-env` to equal that of `workload-probe/hermes-probe-env`; for the
   `deployment` Object to be `Synced=True` and `Ready=False` (its readiness follows the
   Deployment's `Available` condition, which cannot be `True` without nodes); and for
   `status.endpoint` to be `http://hermes.probe.invalid` (the fixture sets `host` and no
   `tlsSecretName`, so the Ingress serves plain HTTP and the endpoint says so).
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
11. **Teardown.** Deletes the five remaining XRs (`probe-manifests`, `probe-hermes`,
   `probe-openclaw`, `probe-openclaw-min`, `probe-helm`; the delete of `probe-helm` is repeated
   here, it was first asked for in step 5) and waits up to 300 s, for those five and for
   `probe-hostpath`, deleted in step 2: no Object or Release labelled with any of the six composite
   names, none of the six XRs, and none of their six target namespaces (`workload-target`,
   `workload-hermes`, `workload-openclaw`, `workload-openclaw-min`, `workload-helm`,
   `workload-hostpath`; the plane's namespace controller runs, so they do go). The publish XRs
   are not in this set: step 7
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
plane booted with the fake tokens: 228 PASS, 0 FAIL, 2 SKIP for the whole of `verify` (the two skips are the opt-in
live round trips). The preset also ran on a real DOKS cluster on 2026-12-05; what that run showed
is under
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
well-formed Release; status fields are published (`status.endpoint` as `http://<host>` when `host`
is set without `tlsSecretName`, hermes only); deletion cascades. For the openclaw preset: the API
server refuses the seven malformed creates of step 4 (among them a `host` without
`trustedProxies` and an empty `image`), the three updates that change, remove or add `host` on an
existing Workload and the one that changes `trustedProxies`; the seven objects are rendered and
applied with the names,
the image the XRD defaults to, the single-replica `Recreate` Deployment, the uid-1000,
read-only-root, drop-`ALL` security context on both the `gateway` and the `init-config`
container, the state volume mounted whole in `init-config` and by its `home` child in `gateway`,
an init script that makes that child with mode 0700 and seeds into it,
the copied env Secret taken with `envFrom`, the default resources, the seeded
`openclaw.json` (bind, port, auth mode, the one allowed origin, the trusted proxies) and the
Ingress with TLS and the
two timeout annotations; `status.endpoint` is `https://<host>` when `host` and `tlsSecretName`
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
.work/native/bin/kubectl --kubeconfig .work/native/home/kubeconfig apply --dry-run=server -f hack/fixtures/workload/providerconfig-local.yaml -f hack/fixtures/workload/secret-hermes-env.yaml -f hack/fixtures/workload/workload-manifests.yaml -f hack/fixtures/workload/workload-hermes.yaml -f hack/fixtures/workload/secret-openclaw-env.yaml -f hack/fixtures/workload/workload-openclaw.yaml -f hack/fixtures/workload/workload-openclaw-min.yaml -f hack/fixtures/workload/workload-publish.yaml -f hack/fixtures/workload/workload-helm.yaml -f hack/fixtures/workload/railwaypublishtarget.yaml -f hack/fixtures/workload/railwaypublishtarget-closed.yaml   # needs a running plane; the two negative fixtures are meant to be refused
```
