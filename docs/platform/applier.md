# The applier

The applier is the owner's credential for declaring platform state: the kubeconfig
`kubeconfig-applier`, a client certificate for the user `control-plane-applier` in the group
`control-plane:appliers`. It is the only identity from outside the container that may create,
change or delete [`KubernetesCluster`](kubernetescluster.md)s and [`Workload`](workload.md)s; the
admin kubeconfig `kubeconfig-external` is refused for those two kinds by
[the one door](../getting-started/deploy-to-railway.md#the-one-door). It is not cluster-admin.
[State and guardrails](../concepts/state-and-guardrails.md) explains the idea behind the door and
the other checks.

**Proof status.** Built on 2026-12-10. The one door and the applier (PR #43) are merged as
`7c0a52a` and deployed to Railway (deployment `1a1d8df0`). They were exercised on the live plane
on 2026-12-10: in server-side dry runs the door refused the admin, the guard refused the applier
in `default` and `crossplane-system`, RBAC forbade the applier's list of Secrets, and
`kubectl auth can-i create railwaypublishtargets` answered no for it; then a namespace, a
`KubernetesCluster`, a Secret and a `hermes` `Workload` were declared with the applier
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
The other refusals on this page come from the native harness. The publish allowlist policy below
(PR #45) is merged as `a88c2d5` and deployed to Railway (deployment `d3c005b0`): the policy was
applied at boot (the banner read `one door: enforced`, with no publish allowlist note), but it
has refused nothing on the live plane, where no `RailwayPublishTarget` existed on 2026-12-10, so
it is proven on the native harness only. The
[roadmap](../roadmap.md) has the current state. The design, and why each rule is there, is
[The one door](../architecture/control-plane.md#the-one-door) on the Architecture page; this page
is what the owner needs to use the credential.

## Getting it

The supervisor issues the certificate at boot and writes `kubeconfig-applier` next to
`kubeconfig-external`, for the same external URL, with the same lifetime and renewal
(`CONTROL_PLANE_CLIENT_CERT_DAYS`, default 90 days, reissued at boot past the midpoint). Download it
as the runbook describes in
[The first deploy, with the CLI](../getting-started/deploy-to-railway.md#the-first-deploy-with-the-cli),
into the gitignored `.work/` directory, and keep it like the admin kubeconfig. The examples on the
platform pages use `kubectl --kubeconfig .work/kubeconfig-applier`.

## What it may do

From its ClusterRole `control-plane-applier`
(`cluster/images/control-plane/manifests/applier.yaml`):

- every verb on `kubernetesclusters` and `workloads`;
- get, list, watch, create, update, patch and delete on namespaces;
- create, update, patch and delete on Secrets, so it creates the Secrets a `Workload` names;
- get, list and watch on `railwaypublishtargets`;
- get and list on `providerconfigs` of `kubernetes.m.crossplane.io` and `helm.m.crossplane.io`,
  and get, list and watch on events (`kubectl describe`).

## What it may not do

- **Read Secrets.** Secrets are write-only for it: never get, list or watch. It cannot read the
  provider tokens or any kubeconfig Secret. Create a Secret with `kubectl create secret`; plain
  `kubectl apply` of a Secret does not work, because client-side apply reads the object first.
  Read Secrets with `kubeconfig-external`.
- **Change `RailwayPublishTarget`s.** It only reads them. The publish allowlist is
  operator-owned, so the identity that declares `Workload`s cannot widen where they publish;
  targets are changed with `kubeconfig-external`.
- **Publish outside a target's allowlist.** The `Workload` Composition enforces this, for every
  writer: nothing is published unless the target exists and lists the Workload's namespace and
  variable. For the applier, the publish allowlist policy (below) adds an early refusal at
  admission when the target it names exists and does not list them. The policy is feedback, not
  the control that enforces the limit.
- **Write in the protected namespaces.** `crossplane-system`, `kube-system`, `kube-public`,
  `kube-node-lease` and `default`: no Secret written there, no such Namespace object changed or
  deleted, and no `KubernetesCluster` or `Workload` created or changed there. Deleting a product
  object left in one of them still works.
- **Change RBAC, the admission policies, CRDs, Compositions or the providers.**

## The layers that check it

| Layer | Where | Refuses |
|-------|-------|---------|
| The one door | ValidatingAdmissionPolicy `control-plane-one-door` (`one-door.yaml`) | Every identity from outside the container except the applier, on create, change and delete of `KubernetesCluster`s and `Workload`s. It does not refuse the applier. |
| The applier guard | ValidatingAdmissionPolicy `control-plane-applier-guard` (`applier-guard.yaml`) | The applier's writes to Secrets in, and to the Namespace objects of, the protected namespaces, and its create or change of a `KubernetesCluster` or `Workload` there. |
| The publish allowlist policy | ValidatingAdmissionPolicy `control-plane-applier-publish` (`applier-publish.yaml`) | The applier's create of a `Workload` with `spec.publish`, or an update that changes `spec.publish`, when the `RailwayPublishTarget` it names exists and does not list the Workload's namespace in `allowedNamespaces` or its variable in `variableNames`. |
| The Composition's allowlist check | The `Workload` Composition, after admission | Publishing for every writer, not only the applier: a target that does not exist, a namespace or variable the target does not list, also when the target is narrowed after the Workload was admitted (the variable is then frozen). It refuses in `status.publish`, not at admission. |

The manifests are in `cluster/images/control-plane/manifests/`. The three policies are evaluated
inside the API server: the door and the guard with `failurePolicy: Fail`, the publish allowlist
policy with `failurePolicy: Ignore`, because it is advisory and must not be able to stop
`Workload` writes. The supervisor applies the guard and the publish allowlist policy at every
boot, with the door on or off.

- **The guard gates the applier's RBAC.** When the guard did not apply, the applier holds no
  rights at all and the `control plane UP` banner says why
  ([the banner table](../getting-started/deploy-to-railway.md#the-one-door)). The RBAC is also
  withheld when `CONTROL_PLANE_CROSSPLANE_NAMESPACE` is not `crossplane-system`.
- **The publish allowlist policy gates nothing** (the owner's decision, 2026-12-10). It is applied
  best effort. When it does not apply, the applier keeps its RBAC, the log carries a `WARNING`,
  and the banner's `one door:` line ends with `the applier publish allowlist is not enforced at
  admission (the Composition still checks, see log)`.

The publish allowlist policy is a second layer over the Composition's check, not a replacement,
and the Composition remains the enforcing layer. The policy's role is early feedback: it reads the
same two lists of the same target, with the same variable name (`variableName` when set, otherwise
`<METADATA_NAME>_ENDPOINT`, `metadata.name` upper-cased with dashes replaced by underscores), so
the owner reads a refusal at admission, and in a server-side dry run
(`kubectl apply --dry-run=server`), instead of in `status.publish` a reconcile later.

It refuses only when the named target exists and does not allow the namespace or the variable.
It admits a `targetRef` that names no target, any publishing `Workload` while no target exists, and
an update that leaves `spec.publish` unchanged, and it checks no identity but the applier
([the list](publish-to-railway.md#the-applier-is-checked-at-admission-too)). Why it admits while no
target exists (`parameterNotFoundAction: Allow`) is the design note under
[The one door](../architecture/control-plane.md#the-one-door).

## When you are refused

The message is in the `kubectl` error, after the name of the policy that refused it.

| Message | Fix |
|---------|-----|
| `changes to KubernetesClusters and Workloads go through the applier identity (kubeconfig-applier); see docs/getting-started/deploy-to-railway.md` | You used another kubeconfig. Run the same command with `--kubeconfig .work/kubeconfig-applier`. |
| `the applier may not write Secrets in, or change, the plane's own and the Kubernetes system namespaces` | The Secret or Namespace is in a protected namespace. Use a namespace of your own, such as `platform`. |
| `the applier may not create or change KubernetesClusters or Workloads in the plane's own and the Kubernetes system namespaces` | The object is in a protected namespace. Create it in a namespace of your own; deleting the old one still works. |
| `the applier may not publish to RailwayPublishTarget <target> from namespace <namespace>; see the target's spec.allowedNamespaces` | The target does not list the Workload's namespace. Use a namespace it lists, or have the operator add the namespace to `spec.allowedNamespaces` with `kubeconfig-external`. |
| `the applier may not publish variable <VARIABLE> to RailwayPublishTarget <target>; see the target's spec.variableNames` | The target does not list the variable. Set `spec.publish.railway.variableName` to a name it lists, or have the operator add the name to `spec.variableNames`. When `variableName` is unset, the name is derived from `metadata.name`. |
| `User "control-plane-applier" cannot ...` (RBAC, no policy named) on a write this page says it may do | The applier's RBAC is not in place. Read the `one door:` line of the `control plane UP` banner ([the banner table](../getting-started/deploy-to-railway.md#the-one-door)) and fix the cause the log names. |

After the operator creates, widens or narrows a target, the policy sees the change within seconds
(the harness waits up to 15 s for it); retry the write.

A `Workload` admitted by all three policies can still be refused by the Composition: read
`status.publish` and the `Published` condition
([Reading the result](publish-to-railway.md#reading-the-result)).

## Limits

The admin kubeconfig is `system:masters`, which RBAC does not stop: it can delete or edit the
policies, or impersonate the applier group with `kubectl --as-group`, which passes the door and
is then held to the guard and the publish allowlist policy like the applier. With the recovery
switch `CONTROL_PLANE_ONE_DOOR=false` the admin changes `Workload`s directly, and only the
Composition checks its publishing. The layers guard against mistakes and stray writes, not against
the plane's own superuser; the supervisor re-applies them at every boot.

The publish allowlist policy reads the `RailwayPublishTarget` CRD. If that CRD is missing or not
established, or one of the policy's expressions fails, the API server's documented behaviour is
to admit the write (`failurePolicy: Ignore`) and the Composition decides; the early refusal at admission is then missing. The
behaviour with the CRD missing has not been run. If the policy ever refuses a `Workload` write
unexpectedly, the runbook has the repair under
[The one door](../getting-started/deploy-to-railway.md#the-one-door) (not run).

There is no revocation: a leaked `kubeconfig-applier` stays valid until it expires, and outside
the protected namespaces it can overwrite or delete any Secret without reading it. The runbook's
[Which kubeconfig for what](../getting-started/deploy-to-railway.md#which-kubeconfig-for-what)
describes what can be done meanwhile.
