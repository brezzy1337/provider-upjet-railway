# Introduction

_Last updated 2026-12-10. This page is the map; [Railway-hosted control plane](control-plane.md)
has the mechanics, [The control-plane image on Railway's builder](control-plane-image.md) the build,
and the [roadmap](../roadmap.md) the status._

The project is a **Kubernetes control plane that runs as one Railway service** and whose objects are
cloud resources rather than pods. An application, typically another Railway service, talks to it
with an ordinary Kubernetes client and declares what it wants; Crossplane and its providers make
the clouds match. The first provider, and the one this repository is, manages Railway itself. The
providers that create Kubernetes clusters on DigitalOcean, AWS and GCP, and the definitions that
put workloads on those clusters, are the next phases.

## The flow, end to end

```mermaid
flowchart LR
    subgraph railway["Railway"]
        app["Your application<br/>(a Railway service)<br/>holds a kubeconfig"]
        subgraph cp["Control plane (one Railway service, one volume, one TCP proxy)"]
            api["kube-apiserver + etcd"]
            xp["Crossplane core<br/>XRDs, Compositions"]
            prw["provider-upjet-railway"]
            pdo["provider-upjet-digitalocean<br/>(Phase 3)"]
            pk8s["provider-kubernetes / helm<br/>(Phase 3)"]
            api --- xp
            xp --- prw
            xp --- pdo
            xp --- pk8s
        end
    end
    rwapi["Railway GraphQL API"]
    subgraph do["DigitalOcean (Phase 3)"]
        doks["DOKS cluster"]
        hermes["Workload: hermes preset, or a custom chart or manifests<br/>Deployment, PVC, Service, Ingress"]
        doks --- hermes
    end
    app -- "1. kubectl / client-go over the TCP proxy" --> api
    prw -- "manages Railway objects" --> rwapi
    pdo -- "2. create cluster" --> doks
    pk8s -- "3. apply workload with the cluster's kubeconfig" --> hermes
    app -. "4. calls the agent on the cluster's ingress" .-> hermes
    prw -. "4b. sets the endpoint as a Variable on the application's service" .-> app
```

1. **Your application** holds the control plane's exported kubeconfig, a 90-day client certificate,
   as a sealed variable, and speaks to the API server over HTTPS through the Railway TCP proxy. It
   uses `kubectl`, `client-go` or any Kubernetes client. Railway's own API plays no part in this
   step; Railway hosts both ends.
2. **A `KubernetesCluster` object** (Phase 3, built 2026-11-28 and proven live with a real DOKS
   cluster on 2026-12-05, again on 2026-12-10 in `nyc3`; a namespaced Crossplane composite
   resource, used directly, no claim) names a provider, a region and a node size. A cluster is
   created with the applier kubeconfig; the admin's is refused by the one door (seen live on
   2026-12-10).
   Crossplane matches it to a Composition, the Composition drives the DigitalOcean provider, and the
   new cluster's kubeconfig comes back inside the control plane as one Secret, written by the
   DigitalOcean provider from its `Cluster`'s connection details and named by the object's
   `spec.connectionSecretName` (default `<name>-kubeconfig`), which the object reports in
   `status.kubeconfigSecretName`; a Crossplane 2.x namespaced composite publishes no connection
   Secret of its own ([Cloud and target-cluster
   providers](control-plane.md#cloud-and-target-cluster-providers) has the finding and the
   constraints on the name).
3. **A `Workload` object** (Phase 3, built 2026-11-29 and proven on the harness against the plane
   itself; the `helm` and `hermes` presets proven live on a DOKS cluster on 2026-12-05, hermes
   again on 2026-12-10) names that
   cluster in `spec.clusterRef` and
   a `spec.preset`: `hermes` for an agent with its own tight schema, `openclaw` for an OpenClaw
   Gateway (PR #30, merged on 2026-12-06 as `6260da7` and deployed to Railway the same day;
   proven live on DOKS on 2026-12-05, without a model call), or `helm` and `manifests` for
   anything else. One Composition branches on the preset and renders provider-kubernetes `Object`s and provider-helm `Release`s pointed at the
   per-cluster `ProviderConfig`s the `KubernetesCluster` composes from that kubeconfig Secret, so
   the Deployment, PersistentVolumeClaim, Service and Ingress, or the chart or manifests, land
   inside the cluster. Nothing in this step goes through
   Railway. [The Workload API](control-plane.md#the-workload-api) has the design and the guardrails,
   [`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md) the
   contract.
4. **The agent answers on the cluster's ingress** (seen live on 2026-12-05, over HTTPS with the
   bearer key), the application calls it there, and the endpoint
   is written back. With the optional `spec.publish.railway` on the `Workload` (Phase 3 item 4;
   PR #26 was merged on 2026-12-04 as `507cf02`, proven on the harness only; the live
   write was not part of the 2026-12-05 run) the Railway provider sets the endpoint,
   `https://<spec.hermes.host>`, as a `Variable` on the application's pre-existing Railway service,
   so the application reads the URL from its own environment after its redeploy instead of a human
   copying it. The Workload names an operator-owned `RailwayPublishTarget` rather than a service:
   that cluster-scoped object holds the service and environment IDs and lists the variable names
   and the namespaces allowed to publish there, and the variable is written only when both are
   listed and the Ingress is ready; a revoked grant freezes the variable instead of deleting it
   ([the contract](../../cluster/compositions/workload/README.md#publishing-the-endpoint-to-railway)).
   The URL carries no credential: the agent's bearer token stays server-side, and the OIDC gateway
   that would make the URL account-protected is a later item, so until it exists the published URL
   is public.

The Railway provider closes the loop and manages the hosting: it writes the agent's endpoint as a
Railway `Variable` on the application's service through the `Workload`'s `publish.railway`, can
describe the control plane's own service, volume and proxy as objects (the roadmap's "provision the
service with this provider"), and put any other Railway resource under the same declarative control
as the clusters.

## What exists and what the flow still needs

| Step | State on 2026-12-10 |
|------|---------------------|
| Control plane on Railway, reachable from a Railway service | done ([2026-11-25 report](../reports/2026-11-25.md)) |
| Manage Railway objects from `kubectl` | done; `Project` proven live, the other eight kinds generated the same way and unproven |
| Composition functions as supervised processes | done 2026-11-26 on the harness and on Railway: a Composition composed a `Project` on the live plane over the internet ([Composition functions](control-plane.md#composition-functions), [2026-11-26 report](../reports/2026-11-26.md)) |
| DigitalOcean provider as a supervised process | built and proven on the harness 2026-11-28; proven live 2026-12-05, when it created and deleted a real DOKS cluster from the plane on Railway (`provider-upjet-digitalocean` v1.0.2, with provider-kubernetes v1.4.1 and provider-helm v1.5.0 beside it; `verify` 113 PASS, 0 FAIL, 2 SKIP with a fake token on 2026-11-28; [Cloud and target-cluster providers](control-plane.md#cloud-and-target-cluster-providers), [2026-11-28 report](../reports/2026-11-28.md), [2026-12-05 report](../reports/2026-12-05.md)) |
| `KubernetesCluster` XRD and a DOKS Composition | built and proven hermetically on the harness 2026-11-28: the XR renders into a DOKS `Cluster` whose connection Secret is named by `spec.connectionSecretName`, and the provider ran Terraform until the DigitalOcean API refused the fake token. Proven live 2026-12-05: one cluster (`sfo3`, `s-1vcpu-2gb`, one node) Ready about 7 minutes after the create, the kubeconfig Secret's keys confirmed, then deleted. The run found a bug with `version: latest` (the fix was applied to the live plane by hand during the run, merged as `9153a8d` in PR #28 and deployed on 2026-12-05 as deployment `b90be3d3`; a create from scratch with it was run on 2026-12-06, and the version resolved to `1.37.2-do.0`, [2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)); the 7-day credential refresh is not proven ([KubernetesCluster](../platform/kubernetescluster.md)). 2026-12-10: `sfo3` refused for capacity twice (422); `nyc3`, one `s-2vcpu-4gb` node, Ready in 6m39s, deleted |
| `Workload` XRD with presets (`hermes`, `openclaw`, `helm` and `manifests`) over provider-kubernetes and provider-helm | harness-proven 2026-11-29: `hermes`, `helm` and `manifests` all render; `manifests` and `hermes` applied onto the plane itself through a harness-only `ProviderConfig/local`. The `openclaw` preset was merged on 2026-12-06 as `6260da7` (PR #30) and deployed to Railway the same day (deployment `a654c8c5`): proven live on DOKS on 2026-12-05 (no model call), on the branch build, and no Workload has been created from the merged image yet; see [What is proven for openclaw](../platform/workload.md#what-is-proven-for-openclaw). Proven live 2026-12-05 for `helm` (ingress-nginx) and `hermes` (the agent answering over HTTPS through the Ingress), after a fix to the hermes container's capabilities found on that run (applied to the live plane by hand during the run, merged as `9153a8d` in PR #28 and deployed on 2026-12-05 as deployment `b90be3d3`); `manifests` ran on DOKS once on 2026-12-06 (one Deployment of two pods, [2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)); a real model call is not proven ([Workload](../platform/workload.md), [The Workload API](control-plane.md#the-workload-api), [2026-11-29 report](../reports/2026-11-29.md), [2026-12-05 report](../reports/2026-12-05.md)); a hermes Workload created on 2026-12-10 without `host` reached `Ready=True` |
| Endpoint written back to the application as a Railway `Variable` | merged 2026-12-04 (PR #26, `507cf02`); built 2026-12-02, redesigned in its fix round on 2026-12-04 and harness-proven only: the `Workload`'s optional `spec.publish.railway` names an operator-owned `RailwayPublishTarget` (the allowlist of service, environment, variable names and namespaces), and the Composition composes a Secret and a `Variable` with the URL computed from the spec once the target lists the namespace and the variable name and the Ingress Object is Ready (CEL-gated to the hermes preset with TLS); a revoked grant freezes the variable; nothing has been run against the Railway API, so no variable has reached Railway yet; the live write was not part of the 2026-12-05 run and needs a target Railway service from the user ([Publish an endpoint to Railway](../platform/publish-to-railway.md), [The Workload API](control-plane.md#the-workload-api), [Terraform concepts](terraform-concepts.md), [`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md), [2026-12-04 report](../reports/2026-12-04.md)) |
| EKS and GKE as further `KubernetesCluster` variants | Phase 4 |

Publishing the control plane as a Railway template waits until Phase 3 is built and tested, so that
a deployer gets what the template's name says.

## How the Railway provider works: Upjet

The provider is generated with [Upjet](https://github.com/crossplane/upjet), which is two things: a
code generator that turns a Terraform provider's schema into Crossplane CRDs and controllers, and a
controller runtime that drives the real Terraform provider at run time. Nothing here converts
Railway into a Terraform schema; that schema is
[terraform-community-providers/terraform-provider-railway](https://github.com/terraform-community-providers/terraform-provider-railway),
written by its maintainers against Railway's GraphQL API. Upjet consumes it.

```mermaid
flowchart TB
    subgraph gen["Generation time: make generate, on a developer machine"]
        direction LR
        schema["Terraform provider schema<br/>(railway_project, railway_service, ...)"]
        cfg["config/<br/>hand-written tuning:<br/>external names, references"]
        upjet["Upjet generator"]
        crds["apis/, package/crds/<br/>CRDs"]
        ctrl["internal/controller/<br/>one reconciler per kind"]
        ex["examples-generated/"]
        schema --> upjet
        cfg --> upjet
        upjet --> crds
        upjet --> ctrl
        upjet --> ex
    end
    subgraph run["Run time: inside the control-plane container"]
        direction LR
        obj["Project object<br/>spec.forProvider"]
        rec["generated controller<br/>(provider-upjet-railway binary)"]
        ws["Terraform workspace<br/>main.tf.json + tfstate"]
        tf["terraform CLI 1.5.7<br/>init, plan, apply, destroy"]
        plugin["terraform-provider-railway 0.6.2<br/>+ not-found patch<br/>(from the image's mirror)"]
        rw["Railway GraphQL API<br/>Authorization: Bearer token"]
        obj --> rec --> ws --> tf --> plugin --> rw
        plugin -. "state" .-> rec
        rec -. "status.atProvider, Ready, Synced" .-> obj
    end
    gen -. "committed, never hand-edited" .-> run
```

**Generation time.** `make generate` reads the Terraform provider's schema and the hand-written
tuning under `config/` and writes the CRDs, the controllers and the examples. They are committed and
never edited by hand; a schema change means regenerating. This step never talks to Railway.

**Run time.** The provider binary built from this repository is a controller manager. For each kind
it watches the API server and, on every reconcile, renders the object's `spec.forProvider` into a
Terraform workspace, runs the real Terraform CLI there (`init` resolves the provider plugin from the
filesystem mirror the image ships, so no registry is contacted; then a refresh-plan to observe,
and `apply` or `destroy`), and reads the state back into `status.atProvider`. The Terraform CLI runs
the Terraform provider as a plugin subprocess, and that binary is the only thing that calls Railway,
with the token from the `ProviderConfig` Secret.

So there are two "providers": the **Terraform provider**, a community Go binary speaking gRPC to
Terraform and GraphQL to Railway, which this repository patches
([The not-found patch](../upstream/not-found-patch.md)) and builds into the image; and the
**Crossplane provider**, this repository, generated controllers plus a thin credentials client,
which never calls Railway itself. Crossplane core sits beside both and knows nothing about Railway;
it provides the `ProviderConfig` plumbing, XRDs and Compositions. The control-plane image is the box
that runs etcd, the API server, Crossplane core and the Crossplane provider together, with Terraform
and the Terraform provider on its filesystem as the execution engine.

The same pattern applies to every later provider: the AWS and GCP family providers are Upjet
generated and bring their own Terraform providers, and so does the DigitalOcean provider chosen on
2026-11-28, `provider-upjet-digitalocean`, which drives `terraform-provider-digitalocean` 2.79.0 from
the same mirror as the Railway one (the hand-written `provider-digitalocean` the roadmap once named is
archived). provider-kubernetes and provider-helm are hand-written native providers with no Terraform
underneath.

## Where to read next

- [Railway-hosted control plane](control-plane.md): the design, the state root, secrets and
  credential lifetimes, capacity.
- [The control-plane image on Railway's builder](control-plane-image.md): what Railway's builder
  accepts and what the first build showed.
- [Terraform concepts and how they map here](terraform-concepts.md): what Terraform does in this
  provider, what Upjet keeps of it, and the reasoning behind the publish allowlist.
- [Deploy the control plane to Railway](../getting-started/deploy-to-railway.md): the runbook.
- [Phase 1 review](../reports/phase-1-review.md) and [Phase 2 review](../reports/phase-2-review.md):
  what each phase delivered, how it was verified, what the reviews changed.
