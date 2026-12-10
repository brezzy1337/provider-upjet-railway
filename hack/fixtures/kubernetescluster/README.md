# kubernetescluster fixture

Harness fixture for `hack/native-cluster.sh verify` (Phase 3, item 2: the DigitalOcean provider and
the plane's `KubernetesCluster` API). Unlike `hack/fixtures/functions-spike/`, which carries its
own throwaway XRD, this directory holds only an XR: the XRD and the Composition it exercises are
the product API under `cluster/compositions/kubernetescluster/`, which the supervisor applies at
boot. Nothing in `cluster/images/control-plane/` reads this directory.

| File      | What it is                                                                                                                                                                 |
|-----------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `xr.yaml` | `KubernetesCluster` `probe` in namespace `kubernetescluster-probe`: `provider: digitalocean`, `region: sfo3`, `nodeSize: s-1vcpu-2gb`, `nodeCount: 1`, `connectionSecretName: probe-kubeconfig`. Selects the Composition through the XRD's `defaultCompositionRef` (`kubernetescluster-digitalocean`). |

## What `verify` does with it (`kubernetescluster_probe`)

1. Waits for the XRD `kubernetesclusters.platform.railway.crossplane.io` to be `Established` and
   for the CompositionRevision of `kubernetescluster-digitalocean` to report `ValidPipeline=True`
   (both functions the pipeline names are registered with the composition capability). A failure
   here ends the probe instead of cascading. Then waits up to 60 s for the generated CRD of the
   same name to list, for `v1alpha1`, exactly the printer columns `PROVIDER REGION VERSION ENDPOINT
   NODE-SIZE NODES CLUSTER-ID` (declared by the XRD) followed by `SYNCED READY COMPOSITION
   COMPOSITIONREVISION AGE` (the five Crossplane appends; `COMPOSITIONREVISION` is priority 1, so
   it shows with `-o wide` only), in that order. A mismatch is one FAIL and does not end the probe;
   the `kubectl get` table check of step 3 is then not run (no SKIP line, nothing counted: the
   CRD FAIL already reports the cause). The exact list is tied to the Crossplane pin
   (`CROSSPLANE_VERSION` in the `Makefile`).
2. Creates the namespace and removes a leftover `probe` XR from an interrupted run (with the
   finalizer cleanup below), so "rendered" cannot be trivially true.
3. Applies `xr.yaml` and waits (90 s each) for a `cluster.kubernetes.digitalocean.m.crossplane.io`
   labelled `crossplane.io/composite=probe` whose `spec.forProvider.region` is `sfo3`,
   `spec.forProvider.nodePool[0].size` is `s-1vcpu-2gb`, `spec.forProvider.nodePool[0].nodeCount`
   is `1`, `spec.forProvider.destroyAllAssociatedResources` is `true` and
   `spec.writeConnectionSecretToRef.name` is `probe-kubeconfig` (the XR's
   `spec.connectionSecretName`); for that Cluster's `spec.forProvider.version` to be `latest` with
   an empty `spec.initProvider` (absent or `{}`: the Composition renders the version the cloud
   reports once `status.atProvider.version` exists, which the fake token never allows, and never
   renders `initProvider`, which fails the provider's refresh; both shapes come from the live run
   of 2026-12-05; the observed-version branch is step 5); for the two composed `ProviderConfig`s
   named `probe`
   (`kubernetes.m.crossplane.io/v1alpha1` and `helm.m.crossplane.io/v1beta1`, resource names
   `providerconfig-kubernetes` and `providerconfig-helm`) to exist in `kubernetescluster-probe`
   with the label `crossplane.io/composite=probe` and
   `spec.credentials.secretRef` `probe-kubeconfig` / key `attribute.kube_config.0.raw_config`;
   for the composed `Role` and `RoleBinding` `probe-dashboard-reader` (the admin dashboard's
   read of this cluster's kubeconfig) to exist in `kubernetescluster-probe` with the label
   `crossplane.io/composite=probe`, the Role with exactly one rule (`apiGroups [""]`,
   `resources [secrets]`, `verbs [get]`, `resourceNames [probe-kubeconfig]`) and the RoleBinding
   with `roleRef` `Role probe-dashboard-reader` and one subject, the Group
   `control-plane:dashboard-readers`; then, with the dashboard's own read-only kubeconfig
   (`.work/native/home/kubeconfig-dashboard`), `kubectl auth can-i get secret/probe-kubeconfig
   -n kubernetescluster-probe` must answer yes (awaited up to 30 s) and `kubectl auth can-i get
   secret/some-other-name` there must answer no (the answer is read from stdout and the exit
   status, so an error is no "no"; can-i decides from RBAC alone, so the Secret need not exist).
   The supervisor writes that kubeconfig only when it starts the dashboard, so the two can-i
   checks are one SKIP line when `CONTROL_PLANE_DASHBOARD` is not `true` for `verify` or `jq`
   or GNU `timeout` is missing on the host; the Role and RoleBinding check runs regardless.
   Run on the harness on 2026-12-09: 285 PASS, 0 FAIL, 2 SKIP, before the review fix round. And for the XR's `status.kubeconfigSecretName` to read `probe-kubeconfig` and
   `status.providerConfig` to read `probe`, both of which the Composition sets from the spec on
   its first pass. The Composition composes no Secret: the DigitalOcean provider writes the
   kubeconfig Secret itself, under the `writeConnectionSecretToRef` name, once a cluster exists,
   and the ProviderConfigs read it from there. Last in this step, and only when the CRD column-list
   check of step 1 passed, `kubectl get` on the XR (default output, not `-o wide`) must print a table whose header starts `NAME PROVIDER REGION VERSION
   ENDPOINT` and whose row starts `probe digitalocean sfo3`: the API server serves the columns, not
   only the CRD lists them. Whitespace is normalised with `awk`, and the row is compared no
   further than `REGION` because `VERSION` and `ENDPOINT` are empty at this point.
4. Waits up to 180 s for the Cluster to reach `Synced=False` with a non-empty message, then
   requires that the message is **not** a Terraform init or mirror failure
   (`Failed to query available provider packages`, `Failed to install provider`,
   `could not retrieve the list of available versions`, `no such file`,
   `executable file not found`) and not a missing-ProviderConfig message
   (`cannot get referenced ProviderConfig`, `cannot get terraform setup`). The message is printed
   on FAIL.
5. Patches the Cluster's status subresource so that `status.atProvider.version` reads
   `1.99.9-do.0` (a deliberately fake slug, standing in for the version the cloud would report),
   then waits up to 120 s for the Cluster's `spec.forProvider.version` to become `1.99.9-do.0`
   with `spec.initProvider` still empty (absent or `{}`). This is the observed-version branch of
   the Composition, the one a real cluster takes after create. It assumes that the provider,
   refused by the API, does not rewrite `status.atProvider`; if the follow check fails, the
   Cluster's `status.atProvider.version`, `spec.forProvider.version` and `spec.initProvider` are
   printed so a rewritten status can be told from a Composition that did not follow. Then waits up
   to 120 s for the XR's `status.version` to read `1.99.9-do.0` too (the Composition copies the
   observed version there; it is what the `VERSION` column prints). If the patch itself fails,
   that is one FAIL and neither of the two checks after it is run.
6. Deletes the XR and checks that the Cluster, both ProviderConfigs, the Role and RoleBinding
   `probe-dashboard-reader` and the XR are gone and that
   no Secret `probe-kubeconfig` remains within 90 s (with the fake token the provider never wrote
   it, so absent is the expected state, not proof of a deletion), then deletes the namespace. The
   ProviderConfigs are composed, so the XR's deletion removes them; no managed resource references
   them here, so they carry no in-use finalizer and need no cleanup of their own.
7. The namespace guard on the dashboard grant (`kubernetescluster_ns_guard_probe`). Removes a
   leftover XR from an interrupted run, then applies a second, minimal `KubernetesCluster`
   `probe-ns-guard` (built inline, the same shape as `xr.yaml`) in the plane's own namespace,
   `${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system}`, with `connectionSecretName:
   probe-ns-guard-kubeconfig`. Waits up to 90 s until the XR has composed the rest: both
   `ProviderConfig`s `probe-ns-guard` exist with the label `crossplane.io/composite=probe-ns-guard`
   and the XR's `spec.crossplane.resourceRefs` lists the `Cluster` and both `ProviderConfig`s
   (absence would be trivially true before that; when the wait fails the assertion is not run, the
   wait's FAIL already counts). Then checks that a KubernetesCluster in the plane's own namespace
   (crossplane-system) gets no dashboard-reader Role or RoleBinding, so a tenant-chosen connection
   Secret name cannot grant the reader a Secret there: no `Role` or `RoleBinding`
   `probe-ns-guard-dashboard-reader` exists in that namespace and `resourceRefs` lists neither
   kind. The Composition compares the literal `crossplane-system`, the supervisor's default.
   Last, deletes the XR with the same teardown and finalizer cleanup as step 6, within its 90 s.
   Added on 2026-12-09 in the review fix round; run on the harness the same day: 289 PASS, 0 FAIL, 2 SKIP.

## The fake-token expectation

The harness boots the plane with the documented fake `DIGITALOCEAN_TOKEN`
(`fake_do_token-for-item2-test`, handed over from a file by `hack/native-cluster-from-files.sh`).
provider-upjet-digitalocean therefore runs `terraform init` from the filesystem mirror and a
refresh against the DigitalOcean API, which refuses the token: the Cluster ends at `Synced=False`
with the API's error in the condition message, the XR stays `Ready=False`, the provider never writes
the `probe-kubeconfig` Secret (there are no connection details to write) and **no cluster is ever
created**. That refusal is the expected outcome and the proof
that the whole chain (Composition, functions, provider, Terraform, mirror) ran; `Ready=True` is
never expected and not checked. The probe is not meant for a plane that holds a real token: there
it would create a billable DOKS cluster for the duration of the probe.

## Finalizer cleanup

A managed resource whose provider cannot reach the cloud API keeps its `finalizer.managedresource.crossplane.io`
finalizer, because every delete attempt fails the same way the observe did, and the composite
waits for its composed resources before releasing itself. `verify` therefore deletes the XR with
`--wait=false`, gives the Cluster 20 s to disappear and then patches its finalizers to `null`
(`kubectl patch cluster.kubernetes.digitalocean.m.crossplane.io <name> -n kubernetescluster-probe --type=merge -p '{"metadata":{"finalizers":null}}'`),
after which the Cluster, both composed ProviderConfigs, the composed Role and RoleBinding and
the XR must be gone, and no
`probe-kubeconfig` Secret remain, within 90 s. Nothing real is leaked by the patch: with the fake token nothing existed on DigitalOcean. On a plane with a real
token never strip a Cluster's finalizer; let the provider delete the cluster.

Validate structurally with:

```sh
.work/native/bin/kubectl --kubeconfig .work/native/home/kubeconfig apply --dry-run=server -f hack/fixtures/kubernetescluster/   # needs a running plane
```
