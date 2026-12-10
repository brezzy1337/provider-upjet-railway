# Publish an endpoint to Railway

A [`Workload`](workload.md) that serves a Hermes agent on an HTTPS host can write that URL to an
existing Railway service as a variable. The application on Railway that calls the agent then reads
the endpoint from its own environment, after its redeploy, instead of a person copying it.
[The publish allowlist](../concepts/publish-allowlist.md) explains the idea; this page is how to
use it.

Use it when the caller is a Railway service and the agent's host may change with the Workload. It
is optional, and it only applies to the `hermes` preset with both `spec.hermes.host` and
`spec.hermes.tlsSecretName` set: only a TLS-protected public hermes endpoint is published. A
Workload of any other preset that sets `spec.publish` is refused at admission: an `openclaw`
endpoint is not published, and `helm` and `manifests` workloads have no endpoint of their own.

**Proof status.** Proven on the native harness only, with fake tokens (`verify` 187 PASS, 0 FAIL,
2 SKIP on 2026-12-04). The Railway API refused the fake token, so no variable has been written to
Railway from a `Workload` yet. The live run of 2026-12-05 proved the cluster and the HTTPS endpoint
that would be published, not the publishing: that needs a target service on Railway and has not
been run. [What is proven and what is
not](#what-is-proven-and-what-is-not) has the detail.

## Two roles

| Role | Does what | Needs |
|------|-----------|-------|
| **Operator** of the control plane | Creates a `RailwayPublishTarget`: which Railway service and environment, which variable names, which namespaces | RBAC on `railwaypublishtargets`, and the IDs of a service and environment that already exist |
| **Author** of the Workload | Names the target in `spec.publish.railway.targetRef` | `create workloads` in a namespace the target lists; no access to the target kind and no Railway ID |

The split is the point. A Workload carries no Railway ID, so its author can only reach the services
the operator listed, under the names the operator listed.

**Which kubeconfig.** On the plane as shipped, both roles are the owner's, through two
kubeconfigs. The author's role goes through the applier kubeconfig `kubeconfig-applier`: it
creates and edits `Workload`s, which
[the one door](../getting-started/deploy-to-railway.md#the-one-door) refuses to the admin
kubeconfig. The operator's role goes through the admin kubeconfig `kubeconfig-external`: the
applier can get, list and watch `RailwayPublishTarget`s but not create, edit or delete them, so
that the identity that declares `Workload`s cannot also widen the allowlist; the door does not
cover the kind, so the admin can. The applier cannot read the composed Secret and `Variable`
either; read them with `kubeconfig-external`
([Which kubeconfig for what](../getting-started/deploy-to-railway.md#which-kubeconfig-for-what)).

### The applier is checked at admission too

When the applier creates a `Workload` with `spec.publish`, or changes its `spec.publish`, the
ValidatingAdmissionPolicy `control-plane-applier-publish` checks the target it names against the
same two lists. When that target exists and does not list the namespace or the variable, the write
is refused before the `Workload` is stored. The check is early feedback, also for a server-side
dry run (`kubectl apply --dry-run=server`). It is a second layer, not the enforcing one: the
Composition's check below still decides what is published, for every writer and after every later
change to a target. The messages and their fixes are on
[The applier](applier.md#when-you-are-refused) (built on 2026-12-10, PR #45, merged as `a88c2d5`
and deployed to Railway as deployment `d3c005b0`, where the policy was applied at boot; proven on
the native harness only, not exercised on the live plane).

What the admission check does not cover, and the Composition does:

- **A `targetRef` that names no existing target**, and any publishing `Workload` while no
  `RailwayPublishTarget` exists at all. The policy admits both, and the Composition refuses them
  with `refused: no RailwayPublishTarget named <ref>`.
- **An update that leaves `spec.publish` unchanged** (a label, another field), the removal of
  `spec.publish`, and the delete of a `Workload`. So after the operator narrows a target, the
  owner can still edit, unpublish or delete an existing `Workload`; the Composition freezes the
  variable ([Revoking a grant](#revoking-a-grant)).
- **Any identity other than the applier.**
- **A boot on which the policy did not apply.** The supervisor applies it best effort and says so
  in the `one door:` line of its banner
  ([the banner table](../getting-started/deploy-to-railway.md#the-one-door)).

A new or changed target reaches the policy within seconds (the harness waits up to 15 s).

## Step 1: the operator creates the target

`RailwayPublishTarget` is cluster-scoped, in `platform.railway.crossplane.io/v1alpha1`. Nothing
reconciles it and it has no status; the `Workload` Composition reads it by name. Create and edit
it with the admin kubeconfig (`kubectl --kubeconfig .work/kubeconfig-external apply -f ...`).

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

| Field | Type | Required | Meaning |
|-------|------|----------|---------|
| `spec.serviceId` | string | yes | UUID of the Railway service that receives the variables. It must already exist in a project the plane's `RAILWAY_TOKEN` covers; the plane creates nothing. |
| `spec.environmentId` | string | yes | UUID of the Railway environment the service runs in. Must already exist. |
| `spec.variableNames` | string[] | yes | 1 to 16 exact variable names that may be written to the service. |
| `spec.allowedNamespaces` | string[] | no | At most 64 namespaces whose Workloads may use the target. |

Three rules to know:

- **An absent or empty `allowedNamespaces` permits nobody.** A target grants nothing until a
  namespace is listed.
- **Names must end in `_ENDPOINT` or `_URL`.** Each name matches
  `^[A-Z][A-Z0-9_]*(_ENDPOINT|_URL)$` and is at most 255 characters.
- **Some names are reserved.** Names starting with `RAILWAY_` are refused, and so are
  `DATABASE_URL`, `DATABASE_PUBLIC_URL`, `DATABASE_PRIVATE_URL`, `REDIS_URL`, `REDIS_PUBLIC_URL`,
  `REDIS_PRIVATE_URL`, `MONGO_URL`, `MONGO_PUBLIC_URL`, `MYSQL_URL`, `MYSQL_PUBLIC_URL` and
  `POSTGRES_URL`.

Listing a name is a statement of ownership. From reading the Railway Terraform provider's source
(not from a run): its variable create is an upsert, so a variable of that name that already exists
on the service is overwritten without an error and is the plane's from then on. Names that are not
listed cannot be written through a `Workload`.

List one namespace per target. See [One writer per variable](#one-writer-per-variable).

## Step 2: the author references it

On a `hermes` Workload that already has `host` and `tlsSecretName`
([the example](workload.md#hermes)), add the `publish` block:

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
  publish:
    railway:
      targetRef:
        name: website
      # variableName defaults to HERMES_DEV_ENDPOINT
```

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `spec.publish.railway.targetRef.name` | string | yes | | Name of the `RailwayPublishTarget`. |
| `spec.publish.railway.variableName` | string | no | `<METADATA_NAME>_ENDPOINT` | Name of the variable. |

The default variable name is `metadata.name` upper-cased with dashes replaced by underscores, plus
`_ENDPOINT`: `hermes-dev` gives `HERMES_DEV_ENDPOINT`. Set or defaulted, the name must be listed in
the target's `spec.variableNames`, and it follows the same suffix and reserved-name rules as the
target's list. When you rely on the default, `metadata.name` must start with a lower-case letter,
contain only lower-case letters, digits and dashes (no dots), and not start with `railway-`;
otherwise rename the Workload or set `variableName`.

The value is not in the manifest and cannot be set: it is `https://<spec.hermes.host>`, computed
from the spec. It is not read back from `status.endpoint`.

## What gets created

The variable is written only when all of this holds: the target exists, it lists the Workload's
namespace, it lists the variable name, and the composed Ingress `Object` is Ready, which means the
Ingress was applied to the cluster, not that the endpoint answers. Then the Composition composes
two resources in the Workload's namespace:

| Kind | Name | What it is |
|------|------|------------|
| `Secret` | `railway-publish-<suffix>` | Holds the URL under the key `value`. A Secret only because the `Variable` kind takes its value from one; the URL is not a credential. |
| `Variable` (`railway.m.crossplane.io/v1alpha1`) | `railway-publish-<suffix>` | The Railway variable: its name, the service and environment IDs from the target, and a reference to the Secret. |

`<suffix>` comes from the target and the variable, not from the Workload: the target name, the
variable name lower-cased with underscores as dashes, and the first 8 hex characters of the sha256
of `<targetRef.name>/<VARIABLE_NAME>`. The example composes
`railway-publish-website-hermes-dev-endpoint-<hash>`. Do not create a Secret or a `Variable` with
such a name yourself in a namespace that publishes.

**Every write redeploys the Railway service.** The Railway Terraform provider redeploys the service
after each create, update and delete of a variable (read in its source, not run). Publishing for
the first time, changing `spec.hermes.host` and removing the variable each restart the application.
Whoever may publish to a service may therefore restart it, which is why the operator lists the
service. An unchanged endpoint changes nothing on Railway.

A change to a target takes effect on the Workload's next reconcile, not instantly: about a minute
in the harness measurements.

## Reading the result

The outcome is one line in `status.publish`, and the same text is the message of the `Published`
condition. The composite's `Ready` condition does not reflect a refusal: a refused Workload whose
agent is running is `Ready=True`, so read `Published`.

```console
kubectl get workload hermes-dev -n platform -o jsonpath='{.status.publish}'
kubectl get workload hermes-dev -n platform \
  -o jsonpath='{.status.conditions[?(@.type=="Published")]}'
```

| `status.publish` | `Published` | Reason | Meaning |
|------------------|-------------|--------|---------|
| `published` | `True` | `Published` | All checks passed; the Secret and the `Variable` are rendered from the spec and the target. |
| `pending: target not fetched yet` | `False` | `Pending` | The Composition ran before Crossplane fetched the target. Transient inside one reconcile. |
| `pending: ingress not ready` | `False` | `Pending` | The grant is fine; the composed Ingress `Object` is not Ready (applied to the cluster) yet. |
| `refused: no RailwayPublishTarget named <ref>` | `False` | `Refused` | `targetRef.name` names nothing. |
| `refused: namespace <ns> may not use target <ref>` | `False` | `Refused` | The Workload's namespace is not in the target's `allowedNamespaces`. |
| `refused: variable <VAR> is not permitted on target <ref>` | `False` | `Refused` | The variable name is not in the target's `variableNames`. |
| `refused: only the https endpoint of a hermes workload is published` | `False` | `Refused` | A second guarantee behind the admission rule; not reachable through an admitted Workload. |
| any `refused` line followed by `; existing variable retained, no further updates` | `False` | `Retained` | The grant was revoked after the variable was published: it is kept as it is. See [Revoking](#revoking-a-grant). |
| any `pending` line followed by `; existing variable retained, no further updates` | `False` | `Pending` | Nothing was revoked: the target is not fetched yet or the composed Ingress `Object` is not Ready, and the variable published earlier is kept meanwhile. |
| either of the two above followed by `; its Secret could not be restored` | `False` | as above | The `Variable` is kept, but no valid URL is left to restore its Secret from, so the Secret is not rendered. |
| (empty) | `False` | `NotRequested` | `spec.publish` was set earlier and has been removed; the condition message is `spec.publish is unset`. A Workload that never set `spec.publish` has no `Published` condition at all. |

Two more status fields go with it:

| Field | Meaning |
|-------|---------|
| `status.publishedVariable` | Name of the Railway variable. Set only while the `Variable` is composed, freshly published or retained; empty otherwise. |
| `status.publishedValue` | The URL last published, carried forward while the variable is retained; empty when nothing is published. |

`published` says the two resources were composed. Whether Railway accepted the write is on the
`Variable` itself, in its `Synced` and `Ready` conditions. The composed Secret and `Variable` also
count toward the Workload's own `Ready`, so a published Workload is `Ready=True` only once the
`Variable` is (read in the Composition, not run against Railway):

```console
kubectl --kubeconfig .work/kubeconfig-external get variable.railway.m.crossplane.io -n platform
```

## Revoking a grant

The operator revokes by removing the namespace or the variable name from the target, or by deleting
the target. **A revoke freezes the variable; it does not delete it.** Nothing is deleted in Railway
and nothing is updated: the variable is kept as it is, and the Workload no longer updates it,
whatever its spec says meanwhile. `status.publish` carries the refusal followed by
`; existing variable retained, no further updates`, and `Published` is `False` with reason
`Retained`. Updates resume when the checks pass again.

The freeze protects against the operator's edit, not against the Workload's author. The author can
still delete the variable, and so redeploy the service, in any of these ways:

- remove `spec.publish` from the Workload;
- delete the Workload;
- change `targetRef.name` or the variable name, which deletes the old pair (and creates a new one
  if the new target grants it).

Editing `serviceId` or `environmentId` on a target that still grants the Workload is not a freeze
but a migration: the `Variable` follows the new IDs, and the Terraform provider is expected to
remove the variable from the old service and create it on the new one, redeploying both (read in
its source, not run).

## One writer per variable

Because the Secret and the `Variable` are named from the target and the variable, a second
`Workload` in the same namespace that publishes the same variable to the same target renders the
same two names. Crossplane does not let it take over resources another Workload controls: the
second Workload stays `Synced=False` and the first keeps its value.

Across namespaces nothing but the target's list prevents two Workloads from publishing the same
variable to the same target and overwriting each other, each write redeploying the service. The
practice is one namespace per target, which the operator sets in `allowedNamespaces`.

## Security notes for operators

- **RBAC on `RailwayPublishTarget` is yours alone.** Whoever may create or edit a target decides
  which Railway services Workload authors can write to and restart. Authors need no access to the
  kind; Crossplane reads it for the Composition. On the plane as shipped only the admin
  kubeconfig `kubeconfig-external` holds that RBAC; the applier kubeconfig only reads the kind
  (get, list, watch on `railwaypublishtargets`), so `kubeconfig-applier` cannot widen the
  allowlist.
- **Do not grant tenants RBAC on `railway.m.crossplane.io` resources.** The allowlist guards the
  `Workload` path only. Someone who can create a `Variable` directly is not stopped by it. Per
  the operator README, nobody but the operator has that RBAC today; nothing in the repository
  grants it.
- **Do not grant tenants write access to the `workloads/status` subresource.** While a variable is
  retained, its Secret is restored from `status.publishedValue` rather than from the Secret in the
  namespace, so that a hand edit of the Secret is put back instead of reaching Railway. Whoever can
  write that status field can change what a retained variable is set to. The applier's role names
  `workloads`, not `workloads/status`, so it does not grant this; the one door does not cover
  status either, so the admin kubeconfig still can.
- **The Railway token is not the limit; the allowlist is.** The plane's `RAILWAY_TOKEN` is a
  workspace or account token (project tokens are refused), and the provider's configuration takes
  nothing but the token, so it can reach every service the token covers. A target that points at
  the wrong service or environment writes the variable there.
- **The URL is public and carries no credential.** It is already in `status.endpoint`, and the
  agent's bearer token (`API_SERVER_KEY`) is not part of it. The gateway that would put the agent
  behind account login is a later item, so publishing the URL grants no access by itself, and the
  bearer token is what authenticates a caller.

## How this compares to Terraform state

The Railway provider runs Terraform underneath, but Terraform's state and its plan-then-apply
workflow do not come along: the Kubernetes object is the record, and a change is applied as soon as
it is observed. The protections Terraform users expect therefore had to be built on the Kubernetes
side, and this feature is where that was done. The table sums up
[State reliability compared](../architecture/terraform-concepts.md#state-reliability-compared).

| | What Terraform gives | What this feature does | Gap that remains |
|---|---|---|---|
| **Ownership** | The state lists exactly what was created or imported; `Create` on an existing object fails by convention | Ownership is declared: only names listed on a target can be written. Listing a name is the equivalent of an `import` block | The plane cannot tell "I created this" from "it was already there"; a listed name that exists is overwritten |
| **Single writer** | A backend lock; one address per object | Inside a namespace, one writer per variable, by naming | No uniqueness across namespaces; only the operator's list prevents a second writer there |
| **Review before change** | `plan`, then a person approves `apply` | Admission rules and the allowlist refuse bad input up front | No preview of a change; a target edit acts within about a minute |
| **Deletion safety** | Destroy is shown in the plan; `prevent_destroy` | A revoke freezes the variable instead of deleting it | Deleting the Workload still deletes the variable, which is its author's intent |
| **Durability** | A remote backend with versioned state | Unchanged by this feature: one etcd on one Railway volume, with two snapshots kept on the same volume | The snapshots are a rollback aid, not a backup: losing the volume loses the record and its snapshots together |
| **Drift** | Reported at the next plan | Unchanged by this feature: detected and corrected on every reconcile | Stronger than Terraform but silent: a hand edit in Railway is reverted without notice |

The first four rows are what the [decisions](../architecture/terraform-concepts.md#decisions) of
2026-12-04 addressed. Durability is the next item: copies of the etcd snapshots off the volume,
then a rendered diff in CI for Composition changes. Neither is built.
[Terraform concepts and how they map here](../architecture/terraform-concepts.md) has the full
analysis, including which claims were read in source, which were run, and which are not verified.

## What is proven and what is not

- **Proven on the native harness** (2026-12-04, `hack/native-cluster.sh verify` with fake tokens,
  187 PASS, 0 FAIL, 2 SKIP): the target CRD with its name rules, the admission rules on the
  Workload, the three refusals, the Secret and the `Variable` being composed with the hashed name,
  a tampered `status.endpoint` not changing the value, the freeze on revoke and the re-grant, a
  hand-edited frozen Secret being put back, the one-writer refusal, the removal, and the
  `Published` condition.
- **Not exercised on the harness:** the `pending: ingress not ready` verdict as such, the `Pending`
  reason on a retained pair, and the `; its Secret could not be restored` verdict.
- **Not run against Railway.** The harness uses fake tokens and the Railway API refuses them. That
  an existing variable is taken over by the upsert, that every write redeploys the service, and
  what editing a target's IDs does, come from reading the Terraform provider's source.
- **Publishing not run live.** On 2026-12-05 a `hermes` Workload on a real DOKS cluster served its
  `https://<host>` endpoint through the Ingress
  ([2026-12-05 report](../reports/2026-12-05.md)), but publishing was not part of that run: it
  needs a target Railway service from the user, and nothing was written to Railway.

The operator's full contract is in
[`cluster/compositions/railwaypublishtarget/README.md`](../../cluster/compositions/railwaypublishtarget/README.md#what-listing-a-name-means),
the Workload side with every edge case in
[`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md#publishing-the-endpoint-to-railway),
and the runs in the [2026-12-04 report](../reports/2026-12-04.md).
