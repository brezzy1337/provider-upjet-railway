# Terraform concepts and how they map here

_Last updated 2026-12-05. Written on 2026-12-03 against branch `phase-3/endpoint-publish` at
`c3717bc` (PR #26). A review, not a record of shipped work: it explains what Terraform does in this
project, maps Terraform's core concepts to their equivalents here, and uses that to settle the
design of the publish allowlist. Every claim is marked as **read** (in source), **run** (on the
native harness) or **not verified**._

## The short answer

This provider uses Terraform in two roles and deliberately not in a third.

1. **Schema source.** `config/schema.json` is the schema of the Railway Terraform provider. Upjet
   reads it and generates the CRDs, Go types and controllers.
2. **Execution engine.** At runtime the provider runs the real Terraform CLI against the Railway
   provider binary to create, read, update and delete.
3. **Not the source of truth.** In plain Terraform the state file records what you own. Here the
   Kubernetes object in etcd is the record, and the Terraform state is a per-resource cache that is
   rebuilt from the object whenever it is missing.

The third point is why the comparison with Terraform matters for PR #26. Terraform's protections
around ownership (it will not manage something it did not create or import, and a plan is shown
before anything changes) live in the state and the plan/apply workflow. Upjet keeps the engine and
drops that workflow, so those protections do not come along. Guards such as the publish allowlist
have to be built on the Kubernetes side.

## How this repository uses Terraform

### Schema (read)

`config/schema.json` holds one provider, `terraform-community-providers/railway`, with nine
resources. `config/provider.go` embeds it and hands it to Upjet; `make generate` produces `apis/`,
`internal/controller/` and `package/crds/`. Each Terraform attribute becomes a CRD field, and its
flags decide where it goes:

| Terraform flag | Becomes | Example |
|---|---|---|
| `required` | a field in `spec.forProvider` plus a CEL rule that it is set in `forProvider` or `initProvider` | `railway_variable.name` |
| `optional` | an optional field in `spec.forProvider` | `railway_service.source_image` |
| `computed` | a field in `status.atProvider` | `railway_variable.project_id` |
| `sensitive` (input) | a `...SecretRef` instead of the field | `railway_variable.value` is `valueSecretRef` |
| `sensitive` (output) | a key in the connection Secret | none in this provider today |

`railway_variable.value` is `required` and `sensitive`. That is the whole reason PR #26 composes a
Secret for a URL that is not secret: the generated `Variable` CRD has no plain `value` field.

The provider block has a single attribute, `token`. There is no scope attribute of any kind, which
matters for the scope question below.

### Execution (read)

`cmd/provider/main.go` builds a `terraform.NewWorkspaceStore` (CLI mode, not Upjet's in-process
mode). `internal/clients/railway.go` (`TerraformSetupBuilder`) resolves the `ProviderConfig`, reads
the token from its Secret and returns it as the Terraform provider configuration. The supervisor
(`start_provider` in `cluster/images/control-plane/control-plane.sh`) sets `TMPDIR=${CONTROL_PLANE_HOME}/tf`
and points the CLI at an offline filesystem mirror holding the Railway provider binary, built from
`v0.6.2` plus `hack/upstream/0001-remove-resource-on-not-found.patch`. Terraform is 1.5.7.

### State (read, Upjet `v2.4.1-0.20260728103920-4f6e6e10dff2`)

Each managed resource gets its own Terraform working directory, `$TMPDIR/<object UID>`
(`pkg/terraform/store.go`, `Workspace`). Before any operation Upjet writes two files there
(`pkg/terraform/files.go`):

- `main.tf.json`: the provider block (with the token), one `resource` block built from
  `spec.forProvider` merged with `spec.initProvider`, with sensitive inputs read from their Secrets.
- `terraform.tfstate`, only if the directory has no state with a non-empty `id` (`EnsureTFState`):
  one resource instance whose attributes are the parameters overlaid with `status.atProvider`, whose
  `id` is derived from the `crossplane.io/external-name` annotation, and whose lineage is the
  object's UID.

So the state is reconstructed from the Kubernetes object at any time: delete the directory, restart
the provider, move to another machine, and the next reconcile rebuilds it. etcd is the source of
truth and the tfstate is a cache. Two consequences worth knowing: the working directory holds the
token and every sensitive value in plain text (files are mode `0600`), and there is no state
locking (every CLI call passes `-lock=false`); Upjet serialises operations per resource in memory.

### Identity (read)

`config/external_name.go` gives all nine resources `config.IdentifierFromProvider`: the external
name is whatever `id` Terraform reports after create, and it is empty before. For
`railway_variable` the upstream `id` is not a server UUID but the composite
`<service_id>:<environment_id>:<name>` (`getVariable` in `resource_variable.go`). A variable's
identity is therefore fully predictable from its spec, which is the root of the takeover question.

### Lifecycle (read)

| Terraform | Upjet (`pkg/controller/external.go`, `pkg/terraform/workspace.go`) |
|---|---|
| `terraform refresh` | Observe, step 1: `terraform apply -refresh-only`. If the resource is gone from the state afterwards, it "does not exist". |
| `terraform plan` | Observe, step 2: `terraform plan -refresh=false`. A non-zero change count means "not up to date". Nobody reviews this plan. |
| `terraform apply` | Create and Update: `terraform apply -auto-approve`. |
| `terraform destroy` | Delete: `terraform destroy -auto-approve`. |
| `terraform import` | Observe, only when `managementPolicies` contains neither Create nor Update (observe-only). |
| `lifecycle.prevent_destroy` | Always written as `true` until the object has a deletion timestamp. A guard against Terraform replacing a resource, not something a user sets. |
| `lifecycle.ignore_changes` | Fields set in `spec.initProvider` and not in `spec.forProvider`. |

The not-found patch exists because of step 1. On the first reconcile the state is seeded with an
empty `id`, and Upjet relies on the provider's `Read` removing the resource from state to learn that
it must create. The stock Railway provider returned an error instead
([The not-found patch](../upstream/not-found-patch.md)).

## The concept map

| Terraform concept | Equivalent here | Where | Gap |
|---|---|---|---|
| Provider schema | Generated CRDs and Go types | `config/schema.json`, `make generate` | None; see the flag table above. |
| `provider` block, aliases | `ProviderConfig` (namespaced) and `ClusterProviderConfig`; a managed resource picks one with `providerConfigRef` | `apis/*/v1beta1/types.go`, `internal/clients/railway.go` | Credentials only. Nothing else can be configured or restricted per config. |
| State | The managed resource in etcd; tfstate is a cache | `pkg/terraform/files.go` (Upjet) | Terraform's "I only manage what is in my state" is gone: state is synthesised from the spec. |
| State locking | In-memory per-resource operation tracking; `-lock=false` | `pkg/terraform/workspace.go` | Fine with one provider process. Two providers reconciling the same object would not be stopped by Terraform. |
| Resource identity | `crossplane.io/external-name` | `config/external_name.go` | For variables the ID is derived from the spec, so two objects with the same spec are the same variable. |
| `import` (adopting an existing object) | Set the external-name annotation; observe-only policy runs `terraform import` | [External names and import](../concepts/external-names.md) | Composite import IDs are not wired up (backlog). Separately, variables are adopted with no import at all; see question 1. |
| Plan, then apply | Observe computes the diff, the reconciler applies it at once | `external.go` `Observe` | No human gate. The gate has to be admission (CEL, policy) or the Composition. |
| Drift detection | Every reconcile refreshes and plans; drift is corrected, not reported | `external.go` `Observe` | A hand edit in Railway is silently reverted. |
| `lifecycle` rules | `managementPolicies`, `initProvider`, `deletionPolicy` | Crossplane core, Upjet | `prevent_destroy` is not user-settable; the closest is a policy without `Delete`. |
| Variable `validation` blocks | CEL `x-kubernetes-validations` and `pattern` on the XRD | `cluster/compositions/workload/xrd.yaml` | CEL sees only the object being written. It cannot look up another object. |
| Sensitive values | `...SecretRef` in, connection Secret out | Generated CRDs | Forces a Secret even for non-secret values. Plain text in the tfstate cache. |
| Modules | XRD (the interface) plus Composition (the body) | `cluster/compositions/` | None that matters here. |
| Workspaces | Namespaces, with namespaced managed resources and `ProviderConfig`s | `railway.m.crossplane.io` | A namespace separates Kubernetes objects, not Railway access: every namespace can use `ClusterProviderConfig/default`. |
| Provider-level guards (`allowed_account_ids` in the AWS provider) | Nothing | `config/schema.json`: the provider takes only `token` | This is the gap PR #26 hit. See question 2. |
| Policy as code (Sentinel, OPA) | Kubernetes admission: CEL on the XRD, `ValidatingAdmissionPolicy`, or a check in the Composition | XRD today | No policy layer is deployed. Webhooks are off on this plane (`--webhook-enabled=false`). |
| `moved` and `removed` blocks | CRD versions and conversion; composed resource names in the Composition | Upjet, Composition | Renaming a composed resource deletes and recreates it. |
| Dependency graph | References (`serviceIdRef`), readiness, and the order a Composition renders in | `config/railway/config.go` | No single graph: each resource retries until its inputs resolve. |

## The four questions for PR #26

### 1. Ownership and takeover (read; not run against Railway)

Terraform's convention is that `Create` fails if the object already exists, so that only an explicit
`import` brings an existing object under management. The Railway provider does not follow it for
variables. `VariableResource.Create` (`internal/provider/resource_variable.go` at `v0.6.2`) calls
the `variableUpsert` mutation with no existence check, reads the variable back, and then calls
`serviceInstanceRedeploy`. `Update` and `Delete` are the same shape: upsert or `variableDelete`,
then redeploy.

Under Upjet the sequence for a variable that someone made by hand is:

1. Observe finds nothing under an empty ID and reports "does not exist".
2. Create runs `terraform apply`, which upserts. The hand-made value is overwritten. No error.
3. The external name becomes `<service>:<environment>:<name>`. The plane now owns the variable.
4. When the Workload is deleted, or `spec.publish` is removed, the provider runs
   `terraform destroy` and the variable is deleted from the service.

So the plane silently adopts, overwrites and later deletes a pre-existing variable. Three further
facts follow from the same code:

- **Every write redeploys the target service.** Create, update and delete each call
  `serviceInstanceRedeploy`. Whoever may publish to a service may restart it.
- **Two Workloads publishing the same variable fight.** Both managed resources resolve to the same
  ID, each sees the other's value as drift, and each correction is an upsert plus a redeploy.
- **Nothing in Terraform, Upjet or Crossplane objects.** There is no place in the chain that asks
  "did I create this?".

This was established by reading the provider and Upjet source. It was not run against the Railway
API, because the harness uses fake tokens.

### 2. Where a scope guard can live

| Place | Works? | Notes |
|---|---|---|
| Terraform provider configuration (the `allowed_account_ids` pattern) | No | The Railway provider's only attribute is `token` (read: `config/schema.json`). |
| A narrower token per tenant, through a namespaced `ProviderConfig` | Only down to a Railway workspace | The provider sends `Authorization: Bearer` only (`internal/provider/client.go`); Railway project tokens use a different header, so project-scoped tokens cannot be used. A workspace token still covers every service in that workspace. |
| CEL on the Workload XRD | Not for an allowlist | CEL cannot read another object. It can enforce shape (the name rules already decided). |
| The Composition reads an operator-owned object | Yes, **run** (question 3) | Guards the Workload path, gives a readable refusal, binds to namespaces. Does not stop someone who can create a `Variable` directly. |
| The provider itself: an allowlist on `ProviderConfig`, checked in `TerraformSetupBuilder` | Yes in principle, **not verified** | The true equivalent of `allowed_account_ids`: it covers every path, including a hand-made `Variable`. Costs Go code and a CRD change in the provider (`apis/*/v1beta1/types.go` is hand-written). |
| `ValidatingAdmissionPolicy` on `Variable` | Plausible, **not verified** | In the API server, no webhook needed. Awkward for "any of several targets" because every bound parameter object must pass. |

The Composition is the only option that is both sufficient for the problem as found (a Workload
author reaching any service) and proven on this plane. The provider-level allowlist is the stronger
guard and becomes necessary on the day anyone other than the operator is given RBAC to create
`railway.m.crossplane.io` resources directly. Today nobody is.

### 3. Reading the allowlist (run on the native harness, 2026-12-03)

`function-go-templating` v0.13.3, the function this plane already supervises, lets a template emit
an `ExtraResources` document; Crossplane (2.2.1 here) fetches the named objects and runs the
template again with them under `.extraResources`. No further function is needed. The earlier claim
in `docs/reports/2026-12-02.md` that an allowlist would need `function-extra-resources` as a fourth
supervised function was wrong and is corrected there.

The spike, on a freshly booted harness plane with the fake tokens: a plain cluster-scoped CRD
standing in for the target object, an XRD with `spec.targetRef.name` and `spec.variableName`, and a
Composition whose template requests the target by name and renders a ConfigMap (standing in for the
`Variable`) only when the checks pass.

```yaml
apiVersion: meta.gotemplating.fn.crossplane.io/v1alpha1
kind: ExtraResources
requirements:
  target:
    apiVersion: allowspike.railway.crossplane.io/v1alpha1
    kind: PublishTargetSpike
    matchName: {{ $ref | quote }}
```

| Case | Result |
|---|---|
| Namespace and variable name both listed on the target | Rendered, with the service and environment IDs taken from the target |
| Target exists, namespace not listed | Nothing rendered; XR status says `refused: namespace team-b may not use target website` |
| Target exists, variable name not listed | Nothing rendered; `refused: variable DATABASE_URL is not permitted on target website` |
| Target does not exist | Nothing rendered; `refused: no PublishTargetSpike named does-not-exist` |
| Operator removes the namespace from the target | The composed resource was deleted 17 s later |
| Operator re-grants and changes the service ID | The composed resource reappeared with the new ID 61 s later |

Three things this shows beyond "it works". Crossplane core needed no extra RBAC to read the new
kind on this plane. Changes to the target take effect on the XR's next reconcile, within about a
minute, not instantly. And revoking a grant deletes the composed resource, which for the real
`Variable` means the variable is removed from the Railway service and the service redeploys.

The spike manifests were applied from outside the repository and removed afterwards; the plane was
shut down. The fix round of PR #26 turned these cases into `hack/native-cluster.sh verify` checks
against the real `RailwayPublishTarget`, Secret and `Variable` kinds.

### 4. The design

**Recommended shape.** An operator-owned, cluster-scoped object, working name
`RailwayPublishTarget`, in the pattern of `StorageClass` and `IngressClass`:

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: RailwayPublishTarget
metadata:
  name: website
spec:
  serviceId: <uuid>
  environmentId: <uuid>
  variableNames: [HERMES_ENDPOINT]   # exact names, each also ending in _ENDPOINT or _URL
  allowedNamespaces: [team-a]        # empty or absent means nobody
```

The Workload carries `spec.publish.railway.targetRef.name` and an optional `variableName`, and no
longer carries raw IDs. The Composition requests the target, renders the Secret and `Variable` only
when the Workload's namespace and variable name are both listed, and otherwise writes the reason to
status and to a condition. The name rules already decided (suffix, reserved names) stay on the XRD
as defence in depth.

How this answers the Terraform comparison: listing a variable name on a target is the equivalent of
an `import` block. It is the operator's explicit statement that the plane owns that name on that
service, and that the service may be redeployed when it changes. Nothing outside the list can be
touched, so a hand-made `DATABASE_URL` cannot be taken over.

**Two refinements, both run on the harness on 2026-12-04** (see
[State reliability compared](#state-reliability-compared)): the composed `Variable` is named from
the target and the variable, not from the Workload, so a second publisher in the same namespace is
refused; and a revoked grant freezes the variable instead of deleting it. As shipped, the name is
derived from the target and the variable plus a short hash of the two, which keeps two different
pairs from reading the same.

## State reliability compared

Terraform's state is what makes it dependable: it records what is owned, admits one writer, shows a
change before making it, and can be stored durably. This section compares each of those with the
plane as it is and as planned ("planned" is the allowlist design above), then lists what brings us
closer.

| What Terraform's state gives | Terraform | Here today | With the planned allowlist | Gap that remains |
|---|---|---|---|---|
| **Record of ownership**: only what was created or imported is managed | The state lists exactly those objects; `Create` on an existing object fails by convention | The managed resource in etcd; the tfstate is synthesised from the spec (read, `files.go`). A variable's ID is `<service>:<environment>:<name>`, so the spec is the ownership | Ownership is declared: only names listed on a target can be written | The plane cannot tell "I created this" from "it was already there" |
| **Single writer** | Backend lock; one address per object | No lock (`-lock=false`), one provider process. Two objects can resolve to one variable and fight (read) | Closed inside a namespace by naming (run, below); across namespaces only the operator's list prevents it | No uniqueness across namespaces |
| **Review before change** | `plan`, then a person approves `apply` | The plan is computed and applied at once (read, `external.go`) | Admission and the allowlist refuse bad input up front | No preview of a change; a target edit acts within about a minute (run) |
| **Deletion safety** | Destroy is shown in the plan; `prevent_destroy` | Deleting the object, or the Composition no longer rendering it, deletes the Railway object | Closed for revokes by freezing (run, below) | Deleting the Workload still deletes the variable, which is the owner's intent |
| **Durability and history** | Remote backend with versioned state | One etcd on one Railway volume. The supervisor snapshots it every maintenance pass and keeps two (`CONTROL_PLANE_ETCD_SNAPSHOT_KEEP`), on the same volume (read, `control-plane.sh`; [Capacity](control-plane.md#capacity-etcd-quota-snapshots-and-memory)) | Unchanged | The snapshots are a rollback aid, not a backup: losing the volume loses the record and its snapshots together |
| **Recovery from a lost state** | Re-import each object | The tfstate cache is disposable: it lives in `${CONTROL_PLANE_HOME}/tf`, outside the volume, and is rebuilt from the objects (read). Losing etcd is the real loss | Unchanged | Re-applied variables would be re-adopted by upsert; projects and services would be created a second time |
| **Crash consistency** | State is written after each resource; a crash can leave an untracked object | crossplane-runtime sets `crossplane.io/external-create-pending` before create and stops with "cannot determine creation result" if the outcome was never recorded (read, `pkg/reconciler/managed/reconciler.go`) | Unchanged | Comparable: a person resolves it, as with a manual import |
| **Drift** | Reported at the next plan | Detected and corrected on every reconcile | Unchanged | Stronger than Terraform but silent: a hand edit in Railway is reverted without notice |
| **Secrets in state** | Plain text in the state file | Encrypted at rest in etcd (a harness check); plain text in the tfstate cache on ephemeral disk | Unchanged | Comparable or better |

The plane already matches or beats Terraform on drift, crash consistency and secrets. It is weaker
on four things: knowing what it owns, single writer, review before a destructive change, and
durability of the record.

### What was run (native harness, 2026-12-04)

The allowlist spike from question 3, with two changes to the template: the composed resource's name
is `publish-<target>-<variable>`, and when the check fails but the resource is already in
`.observed.resources`, the template renders it again exactly as observed.

| Case | Result |
|---|---|
| A second XR in the same namespace publishes the same variable to the same target | Refused. The second XR stays `Synced=False` ("Unsynced resources"); the first XR's resource keeps its value and owner, and the first XR stays Ready |
| The second XR is deleted | The first XR's resource is untouched |
| The operator removes the namespace from the target | The resource stays. Status: `refused: namespace team-a may not use target website; existing variable retained, no further updates` |
| The Workload's author changes the value while revoked | The resource keeps the old value |
| The operator deletes the target | The resource stays; status names the missing target |
| The Workload's author deletes the XR | The resource is deleted |

Limits of this evidence: the stand-in is a ConfigMap, not a Railway `Variable`, so it shows what
Crossplane does, not what Railway does. The frozen XR still reported Ready, so the real design needs
its own condition for "revoked". The second publisher's message is terse and should be improved.

### Measures, in order of value

1. **Copy the snapshots off the volume.** The snapshots and the restore procedure exist; what is
   missing is a copy that survives the volume. This is the equivalent of a remote backend and the
   largest remaining gap. Its own change (Images and Harness domains), not part of PR #26.
2. **Revoke means freeze.** Proven above. Nothing is destroyed unless the Workload's author asks.
   It also removes the ordering trap between a Composition allowlist and a provider allowlist,
   because a revoke never requests a delete. The shipped freeze restores the Secret from
   `status.publishedValue`, the URL last published, rather than from the observed Secret as the
   spike did, because the security re-review found that the observed Secret is tenant-writable.
3. **One writer per variable.** Proven above within a namespace. Document one namespace per target
   for the rest.
4. **Strict create (optional).** A second upstream patch that makes `Create` fail when the variable
   exists, with adoption only by setting the external-name annotation, which is Terraform's
   `import`. Closest to Terraform; costs a carried patch. **Not verified.** The crash window is
   already covered by `external-create-pending`, so it adds no new failure mode.
5. **A plan a person can read.** Run `crossplane render` for Composition changes in CI and post the
   rendered diff on the PR. It previews a Composition change, not a runtime edit to a target (which
   measure 2 makes safe). **Not verified.**
6. **Keep on delete (optional).** A per-target choice to leave the variable in Railway when the
   Workload goes, using `managementPolicies` without `Delete`. **Not verified.**

## Decisions

Decided by the user on 2026-12-04, each as recommended above.

1. **Where the allowlist is enforced.** In the Composition, reading `RailwayPublishTarget`. A
   provider-level allowlist on `ProviderConfig` is deferred until someone other than the operator
   can create `railway.m.crossplane.io` resources directly.
2. **Namespace binding.** Required; an empty or absent list means nobody.
3. **Takeover of a variable the plane did not create.** Allowed only for names the target lists,
   which is the operator's declared ownership. No second upstream patch.
4. **When it ships.** In PR #26's fix round. `targetRef` replaces `serviceId` and `environmentId`.
5. **What a revoke does.** Freeze: the variable is retained and no longer updated; it is
   deleted only when the Workload's author removes `spec.publish` or the Workload. A frozen
   Workload carries its own condition.
6. **One writer per variable.** The composed `Variable` is named from the target and the variable
   name; one namespace per target is the documented practice.
7. **Durability.** Off-volume snapshot copies are the next item after PR #26, then the rendered
   diff in CI. Strict create and keep-on-delete stay optional.

## Status of PR #26

PR #26 was merged on 2026-12-04 as `507cf02`. The dated record of the fix round that implements
the decisions above is in the [2026-12-04 report](../reports/2026-12-04.md), the merge in the
[2026-12-05 report](../reports/2026-12-05.md), and the feature as a user sees it in
[Publish an endpoint to Railway](../platform/publish-to-railway.md).
