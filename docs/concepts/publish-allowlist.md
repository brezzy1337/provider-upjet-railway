# The publish allowlist

A [`Workload`](../platform/workload.md) runs an agent on a cluster the control plane provisioned.
The application that calls the agent often runs on Railway, and it is convenient for the plane to
write the agent's URL into that application's environment as a Railway variable. But the plane's
Railway token reaches every service the token covers, the Workload's author does not own the
service, and a variable write redeploys it (read in the Railway Terraform provider's source, not
run). The publish allowlist is the answer to "which Workloads may write which variables on which
service": an object the operator of the plane writes, and the only way a `Workload` gets to
Railway.

## The grant

A `RailwayPublishTarget` is one grant. It is a cluster-scoped object that names one existing
Railway service and environment and carries two lists: the namespaces whose Workloads may use it
(`allowedNamespaces`) and the exact variable names they may write (`variableNames`).

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: RailwayPublishTarget
metadata:
  name: website
spec:
  serviceId: 00000000-0000-0000-0000-000000000000
  environmentId: 00000000-0000-0000-0000-000000000000
  variableNames: [HERMES_DEV_ENDPOINT]
  allowedNamespaces: [platform]
```

Nothing reconciles the object and it has no status; it is read by name, in the pattern of
`StorageClass` and `IngressClass`. A target without `allowedNamespaces` permits nobody, so a
grant does nothing until a namespace is listed. Listing a variable name is a statement of
ownership: the plane may create, overwrite and later delete a variable of that name on that
service. The field rules are under
[Step 1: the operator creates the target](../platform/publish-to-railway.md#step-1-the-operator-creates-the-target).

## The request

A `Workload` asks to publish by naming a target in `spec.publish.railway.targetRef`, with an
optional `variableName`. That is all it can choose. The service and environment IDs always come
from the target, never from the Workload, and the value is computed from the Workload's own host,
so a Workload carries no Railway ID and cannot set what is written.

## Two roles

The **operator** of the plane grants: creates, widens, narrows and deletes targets. The
**author** of a Workload references: names a target and nothing more. The split is the point. An
author can reach only the services the operator listed, under the names the operator listed, and
the identity that declares Workloads cannot widen its own grant: the applier, the credential
Workloads are declared with, can read targets but not change them.

## Checked twice

- **By the Workload Composition, which enforces.** The Composition is the template Crossplane
  runs to turn a `Workload` into resources. On every reconcile it reads the named target and
  renders the Railway variable only when the target exists, lists the Workload's namespace and
  the variable name, and the composed Ingress `Object` is Ready, which means the Ingress was
  applied to the cluster, not that the endpoint answers. It sees every Workload, whoever wrote
  it, and every later change to a target. Its verdict is in the Workload's status, a reconcile
  after the write
  ([Reading the result](../platform/publish-to-railway.md#reading-the-result)).
- **At admission, for the applier, which advises.** An admission policy makes the same comparison
  when the applier creates a publishing `Workload` or changes its `spec.publish`, and refuses the
  write before it is stored when the named target exists and does not list the namespace or the
  variable. It sees less on purpose: only the applier, only that moment, and it admits a name
  that matches no target. Its worth is the early answer, also in a server-side dry run.

The admission check never replaces the Composition's. A `Workload` it admits can still be refused
by the Composition, and when the policy cannot be evaluated the write is admitted and the
Composition decides ([State and guardrails](state-and-guardrails.md#fail-closed-and-advisory)).

## Revoking

Revoking is editing or deleting the target: remove the namespace or the variable name, or delete
the object. Because the Composition checks on every reconcile, the change takes effect on each
Workload's next reconcile, without touching the Workload. A revoke freezes a variable that was
already published; it does not delete it.
[Revoking a grant](../platform/publish-to-railway.md#revoking-a-grant) says what the author can
still do afterwards.

## What it is not

The allowlist guards the `Workload` path only. Someone with RBAC to create a Railway `Variable`
object directly is not stopped by it. The full list of limits is under
[Security notes for operators](../platform/publish-to-railway.md#security-notes-for-operators).
Publishing is proven on the native harness only: no variable has been written to Railway from a
`Workload` yet.

## Read next

- [Publish an endpoint to Railway](../platform/publish-to-railway.md): the steps, the fields and
  every verdict.
- [The applier](../platform/applier.md): the credential Workloads are declared with, and each
  admission refusal with its fix.
- [The one door](../architecture/control-plane.md#the-one-door): the design of the admission
  check.
- [State and guardrails](state-and-guardrails.md): where this check sits among the others.
