# State and guardrails

The [Railway-hosted control plane](../architecture/control-plane.md) is a Kubernetes API server
plus Crossplane in one Railway service. What it should manage, and its record of what exists, are
objects in its own etcd. Nothing sits between a write to that API and the clouds: a change is
acted on as soon as it is stored. So the plane guards the writes themselves. This page explains
where the state lives and which checks a write passes; the linked pages have the rules, the
messages and the runbook.

## Where the state lives

etcd, the database behind the API server, keeps its data on the service's one Railway volume,
under [the state root](../architecture/control-plane.md#the-state-root), next to the plane's
certificates. Each `KubernetesCluster`, `Workload` and Railway object is one Kubernetes object
there, and that object is both the desired state (`spec`) and the record of what exists (`status`
and the external name).

What the API server stores there is encrypted at rest with one key the owner supplies. Until
2026-12-13 only `Secret` objects were encrypted; a change built that day covers custom resources
and every other resource type as well, all but Events and Leases, which are short-lived. That
change is on a branch, not merged and not deployed, so the plane on Railway still has the earlier
coverage. An existing plane brings its stored objects under the new coverage by itself, on its
first boot with the new image
([Encryption at rest and key rotation](../getting-started/deploy-to-railway.md#encryption-at-rest-and-key-rotation)).

There is no state file you keep or back up and no Git repository the plane syncs from. The owner
decided on 2026-12-09 that the plane acts like Terraform inside Railway, with etcd on the volume
as the state (no GitOps, no external repository).

Compared with Terraform: the two Upjet providers (Railway and DigitalOcean) still run the
Terraform CLI underneath, but its state file is only a per-resource cache, rebuilt from the
Kubernetes object whenever it is missing (read in Upjet's source, not run here). There is no
`plan` that a person approves before `apply`; the difference is computed and applied on every
reconcile, which also means drift is corrected rather than reported (read in Upjet's source, not
run here). And there is no remote backend: the supervisor keeps etcd snapshots on the same
volume, which are a rollback aid, not a backup. Since 2026-12-10 Railway's own backup schedule is
on for that volume (owner-reported, not verified from a session): it covers corruption and a bad
deploy, not a wiped volume or a lost project or account, and no copy outside Railway exists
([Capacity](../architecture/control-plane.md#capacity-etcd-quota-snapshots-and-memory)).
[Terraform concepts and how they map here](../architecture/terraform-concepts.md) goes through
each idea (state, plan, apply, locking, backup) with what was read in source and what was run.

## The path of a write

Because nothing reviews a change after it is stored, the checks are at the API server, before the
object is stored, and in the Composition, before anything is sent to a cloud. The first three
checks concern writes by the applier and the two product kinds, `KubernetesCluster` and
`Workload` (the door covers only the two kinds; the applier's RBAC and its guard also cover
Namespaces and Secrets); the last two concern only a `Workload` that asks to publish its endpoint
to Railway.

```mermaid
flowchart LR
    w["A write to a<br/>KubernetesCluster or Workload"]
    subgraph api["kube-apiserver"]
        door["The one door"]
        rbac["The applier's RBAC<br/>and its guard"]
        pub["The publish allowlist check<br/>(advisory, publishing Workloads)"]
    end
    etcd[("etcd on the<br/>Railway volume")]
    comp["The Workload Composition:<br/>its own allowlist check"]
    rw["Railway variable"]
    w --> door
    w --> rbac
    w --> pub
    door -- "admitted" --> etcd
    rbac -- "admitted" --> etcd
    pub -- "admitted" --> etcd
    etcd -- "every reconcile" --> comp
    comp -- "only when the target allows it" --> rw
```

A write is stored only when every check that applies to it admits it; RBAC authorizes before
admission, and the door, the guard and the publish check each match by identity and kind.

| Layer | What it decides | If it cannot decide |
|-------|-----------------|---------------------|
| **The one door** | Who may create, change or delete a `KubernetesCluster` or a `Workload`: the applier identity and the plane's own controllers. Every other identity from outside the container is refused, the admin kubeconfig included. | The write is refused. |
| **The applier identity** | What the applier may touch at all. It is a least-privilege client, bound by RBAC: the two product kinds, namespaces, Secrets write-only. It is not cluster-admin. | Without its RBAC the applier has no rights. |
| **The applier guard** | Where the applier may write. RBAC cannot exclude a namespace, so an admission policy keeps the applier out of the plane's own namespace and the Kubernetes system namespaces. The supervisor grants the applier's RBAC only once the guard is in place. | The write is refused. |
| **The publish allowlist check at admission** | Whether the applier's publishing `Workload` names a target that lists its namespace and variable. It is early feedback for the applier, nothing more. | The write is admitted and the Composition decides. |
| **The Composition's allowlist check** | Whether anything is published to Railway, for every writer and on every reconcile. This is the enforcing layer for publishing. | Nothing new is published; the verdict is in the Workload's status. |

The door, the guard and the admission check are `ValidatingAdmissionPolicy` objects, a Kubernetes
built-in that the API server evaluates itself. No webhook is involved, which this plane could not
serve. [The publish allowlist](publish-allowlist.md) explains the last two rows.

## Fail closed and advisory

An admission policy has a `failurePolicy`: what the API server does when the policy cannot be
evaluated. The two settings divide the layers into two kinds.

- **Fail closed.** The door and the guard have `failurePolicy: Fail`. They are enforcing controls,
  so a policy that cannot be evaluated must refuse the write rather than let it through.
- **Advisory.** The publish allowlist check has `failurePolicy: Ignore`. The Composition makes the
  same check for every writer, so the admission check adds only an earlier and more readable
  refusal, also in a server-side dry run. A layer that is redundant must not be able to stop
  `Workload` writes, so when it cannot be evaluated the write is admitted and the Composition
  still decides.

The same split shows at boot: the applier gets no rights until the guard applied, while a publish
check that did not apply costs only the early refusal. The reasoning for each choice is under
[The one door](../architecture/control-plane.md#the-one-door) on the Architecture page.

## Who may write

- **The applier** (`kubeconfig-applier`) declares platform state. It is the only identity from
  outside the container that the door lets change the two product kinds.
  [The applier](../platform/applier.md) says what it may and may not do.
- **The admin** (`kubeconfig-external`) does everything else, such as editing a
  `RailwayPublishTarget` and reading Secrets, and is refused by the door for the two product
  kinds ([Which kubeconfig for what](../getting-started/deploy-to-railway.md#which-kubeconfig-for-what)).
- **The plane's own controllers** (Crossplane, the providers, the garbage collector) pass the
  door, because they finish what a declared object started. Their identities never leave the
  container.
- **The dashboard generator** has a read-only identity and can change nothing on the plane
  ([What the generator holds](../platform/admin-dashboard.md#how-the-endpoint-works)).

The layers guard against mistakes and stray writes, not against the plane's own superuser: the
admin identity can remove a policy. What it can still do is stated under
[Limits](../platform/applier.md#limits).

## Kept in place at every boot

The policies and the applier's RBAC are files in the image. The supervisor, the bash script that
starts and watches every process of the plane, applies them at every boot, right after the API
server is ready and before Crossplane or any provider starts. A hand edit of a policy therefore
lasts until the next restart. A failure in this step never stops the boot: it is a `WARNING` in
the log, and the `one door:` line of the `control plane UP` banner reports the outcome.

One setting, `CONTROL_PLANE_ONE_DOOR`, is the recovery switch that turns the door off. The
runbook has the banner states, the switch and the repairs:
[The one door](../getting-started/deploy-to-railway.md#the-one-door).

## What is built and what is planned

As of 2026-12-13, of the order the owner set (identity, one door, plan/apply, the UI):

- **Built, merged and deployed to Railway:** the dashboard generator's read-only identity
  (PR #42), the one door with the applier and its guard (PR #43), and the publish allowlist check
  at admission (PR #45).
- **Exercised on the live plane on 2026-12-10:** the door, the applier's rights and its guard.
  The door refused the admin, the guard refused the applier in `default` and
  `crossplane-system`, RBAC kept the applier from reading Secrets, and a cluster and a `hermes`
  `Workload` were declared through the applier
  ([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)
  lists what was run). The full set of cases is proven on the native harness only.
- **Proven on the native harness only:** the publish allowlist check at admission. On the live
  plane the policy is applied at boot, but it has refused nothing there: no
  `RailwayPublishTarget` existed on that plane on 2026-12-10 and nothing has been published.
- **Backup:** Railway's volume backup schedule is on since 2026-12-10 (owner-reported). A copy
  outside Railway and a proven restore are not built.
- **Built on a branch on 2026-12-13, not merged or deployed:** encryption at rest for every
  resource type, where only Secrets were covered before. Run by hand on the native harness only
  ([2026-12-13 report](../reports/2026-12-13.md)).
- **Planned, not built:** a `plan`/`apply` command over manifest files, the off-volume snapshot
  backup that goes with it, and the new dashboard UI.

The [roadmap](../roadmap.md) is the current status and is edited in place; the
[2026-12-10 report](../reports/2026-12-10.md) has the runs and their numbers.

## Read next

- [The publish allowlist](publish-allowlist.md): the grant a `Workload` needs to write to Railway.
- [The applier](../platform/applier.md): the credential, each refusal and its fix.
- [The one door](../architecture/control-plane.md#the-one-door): the design, rule by rule.
- [Terraform concepts and how they map here](../architecture/terraform-concepts.md): the full
  comparison.
- [Deploy the control plane to Railway](../getting-started/deploy-to-railway.md#the-one-door): the
  operator's runbook.
