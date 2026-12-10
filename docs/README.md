# provider-upjet-railway

`provider-upjet-railway` is a [Crossplane](https://crossplane.io) provider that manages
[Railway](https://railway.com) resources from Kubernetes. You describe a Railway project, service or
variable as a Kubernetes object, and the provider keeps Railway in sync with it.

It is generated with [Upjet](https://github.com/crossplane/upjet) from the community Terraform
provider for Railway. Upjet wraps each Terraform resource in a Kubernetes custom resource and a
controller that drives Terraform under the hood, so the provider inherits the Terraform provider's
schema, behaviour and bugs.

## What you get

| Kind                 | Railway object                          |
|----------------------|-----------------------------------------|
| `Project`            | A project                               |
| `Environment`        | An environment inside a project         |
| `Service`            | A service (image or repo based)         |
| `Variable`           | One service variable in one environment |
| `VariableCollection` | Several service variables at once       |
| `SharedVariable`     | A project-level shared variable         |
| `CustomDomain`       | A custom domain on a service            |
| `ServiceDomain`      | A Railway-provided `*.up.railway.app` domain |
| `TCPProxy`           | A TCP proxy in front of a service       |

All kinds live in `railway.crossplane.io/v1alpha1` (cluster-scoped) and `railway.m.crossplane.io/v1alpha1`
(namespaced). [API groups and kinds](concepts/api-groups-and-kinds.md) explains why.

## Platform APIs

The [Railway-hosted control plane](architecture/control-plane.md) built around this provider serves
three more kinds, in the group `platform.railway.crossplane.io`. They are not part of the provider
package: the control plane applies them at boot from `cluster/compositions/`. `KubernetesCluster`
and `Workload` were proven live on a DigitalOcean cluster on 2026-12-05 and 2026-12-10;
`RailwayPublishTarget` (publishing to Railway) is proven on the native harness only.

| Kind                   | What it does                                                             |
|------------------------|--------------------------------------------------------------------------|
| `KubernetesCluster`    | Provisions a DigitalOcean Kubernetes cluster                             |
| `Workload`             | Runs Hermes, OpenClaw, a Helm chart or plain manifests on such a cluster |
| `RailwayPublishTarget` | Lets a `Workload` write its HTTPS endpoint to a Railway service variable |

[Platform APIs overview](platform/overview.md) has the flow from a cluster to an endpoint published
on Railway.

## Why it exists

The provider is the first building block of a
[Crossplane control plane hosted on Railway](architecture/control-plane.md) (start with the
[Introduction](architecture/introduction.md); then its
[Phase 1 review](reports/phase-1-review.md), [Phase 2 review](reports/phase-2-review.md) and
[image build notes](architecture/control-plane-image.md)): a nodeless Kubernetes
API server plus Crossplane running inside a single Railway service, provisioning Kubernetes clusters
on DigitalOcean, AWS and GCP from cloud-agnostic claims. This provider lets that control plane manage
Railway itself, including, eventually, its own hosting.

## Where to go next

* [Authentication](getting-started/authentication.md): which Railway token works and how to wire it.
* [Development](getting-started/development.md): toolchain, scripts and the generate loop.
* [Architecture introduction](architecture/introduction.md): the flow from an application on Railway
  to a workload on a provisioned cluster, what exists today, and how Upjet works.
* [Deploy the control plane to Railway](getting-started/deploy-to-railway.md): the service, volume,
  TCP proxy and three secrets; the smoke test; publishing it as a template (deferred to Phase 3).
* [Resources](resources/overview.md): every kind, its references and what has been tested live.
* [Platform APIs](platform/overview.md): `KubernetesCluster`, `Workload` and publishing a
  workload's endpoint to Railway, with examples and field tables.
* [Roadmap](roadmap.md): current status and the phased plan.
* [Development reports](reports/README.md): dated records of what each working session shipped,
  verified, decided and left open.
