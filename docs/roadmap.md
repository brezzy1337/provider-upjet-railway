# Roadmap and status

_Last updated 2026-12-29._

## End goal

A Crossplane control plane hosted on Railway provisions Kubernetes clusters on DigitalOcean (then
AWS and GCP). Inside those clusters will run [Hermes](https://hermes-agent.nousresearch.com) AI agent
instances, to be reached from the user's Railway-hosted application over the cluster's ingress.
The cluster and workload APIs are built, and on 2026-12-05 the plane provisioned its first live
DOKS cluster and a Hermes agent on it answered over HTTPS through the cluster's ingress
([2026-12-05 report](reports/2026-12-05.md)). Hermes is a Kubernetes workload, not a Railway service, so this provider's job is the Railway side only:
the control-plane service itself and the user application. See
[Architecture](architecture/control-plane.md).

## Where things stand

| Area | Status |
|------|--------|
| Code generation | Done. Nine resources generated from `terraform-community-providers/railway` 0.6.2 with Upjet v2.4.1 (pre-release build). `make generate` re-run 2026-11-20 reproduces the committed tree exactly. |
| Build and unit tests | Passed 2026-11-20 on Go 1.26.11: `go build`, `go test`, `golangci-lint` with 0 issues. The patched Terraform provider builds from `hack/upstream/` and its tests pass. |
| Live verification | `Project` create → visible in Railway → delete → gone, via kind + Crossplane 2.2.1 + the provider out-of-cluster (2026-08-25, repeated through the native control plane 2026-08-26, and over the internet from the Railway-hosted control plane 2026-11-25). No other kind has been exercised live. |
| Upstream dependency | Blocked on [PR #93](https://github.com/terraform-community-providers/terraform-provider-railway/pull/93) (open, no activity since 2026-08-25). Upstream shipped 0.6.3 on 2026-10-19 **without** the fix. We build from a patch; see [The not-found patch](upstream/not-found-patch.md). |
| Control plane | Phase 1 done; merged to `main` 2026-11-21 (PR #3): `cluster/images/control-plane/` and `hack/native-cluster.sh`. Results and review findings in the [Phase 1 review](reports/phase-1-review.md). Phase 2 started 2026-11-21: B1 (PR #5), B2 (PR #6), B3 (PR #7), B4 (PR #8), B5 (PR #9) and etcd client authentication (PR #10) done and reviewed in the [Phase 2 review](reports/phase-2-review.md). **Deployed to Railway 2026-11-25** (project `do-k8-crossplane-control-plane`, service `control-plane`, sfo): boots in 16 s, reachable over the internet through the TCP proxy, `Project` smoke test passed; two deploy-day fixes, PR #13 (Dockerfile for Railway's validator) and PR #14 (token character set). Phase 2 done; see the [2026-11-25 report](reports/2026-11-25.md). Phase 3 under way: item 1, composition functions as supervised processes, **done 2026-11-26 on the harness and on Railway** (design in [Composition functions](architecture/control-plane.md#composition-functions), the runs in the [2026-11-26 report](reports/2026-11-26.md)). Item 2, DigitalOcean, **proven live 2026-12-05**: provider-upjet-digitalocean, provider-kubernetes and provider-helm as supervised processes, the `KubernetesCluster` XRD and its DOKS Composition, built and proven on the harness 2026-11-28 with a fake token (`verify` 113 PASS, 0 FAIL, 2 SKIP); on 2026-12-05 the Railway-hosted plane (`main` `5d26702`) created a real cluster (`sfo3`, `s-1vcpu-2gb`, one node), Ready about 7 minutes after the create, and deleted it again. On 2026-12-10 `sfo3` was refused twice for capacity (HTTP 422); `nyc3` with one `s-2vcpu-4gb` node was Ready in 6 minutes 39 seconds. The 7-day credential refresh is not proven ([Cloud and target-cluster providers](architecture/control-plane.md#cloud-and-target-cluster-providers), [2026-11-28 report](reports/2026-11-28.md), [2026-12-05 report](reports/2026-12-05.md)). Item 3, the `Workload` XRD with presets, **harness-proven 2026-11-29, `helm` and `hermes` proven live 2026-12-05**: ingress-nginx through the `helm` preset, and a Hermes agent answering over HTTPS through the Ingress with its bearer key; the `manifests` preset ran on DOKS once on 2026-12-06 ([2026-12-06 report](reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)); a real model call is not proven ([The Workload API](architecture/control-plane.md#the-workload-api), [2026-11-29 report](reports/2026-11-29.md), [2026-12-05 report](reports/2026-12-05.md)). A fourth preset, `openclaw` (an OpenClaw Gateway), was **merged on 2026-12-06 as `6260da7` (PR #30) and deployed to Railway the same day (deployment `a654c8c5`)**: **proven live on DOKS on 2026-12-05 from the branch's build (start-up, endpoint, Control UI page; no model call)**; no Workload has been created from the merged image yet ([What is proven for openclaw](platform/workload.md#what-is-proven-for-openclaw)). The live run found two Composition bugs (`version: latest` sent to the upgrade endpoint on every reconcile; the hermes container crash-looping with all capabilities dropped); the fixes were applied to the live plane by hand during the run, merged as `9153a8d` (PR #28) and deployed to Railway on 2026-12-05 (deployment `b90be3d3`), and the two Compositions the plane loaded from the image were read back with both fixes; the next hermes Workload was created on 2026-12-10, without `host`, and reached `Ready=True` ([Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)). The openclaw run of 2026-12-05 created two clusters through that plane; its `helm` and `openclaw` Workloads used the PR #30 branch's `Workload` XRD and Composition, loaded by hand; the deploy of 2026-12-06 replaced those copies with the image's. Item 4, the endpoint written back to a pre-existing Railway service as a `Variable` (`spec.publish.railway`), **merged 2026-12-04 (PR #26, `507cf02`); built 2026-12-02, redesigned in its fix round on 2026-12-04 and harness-proven only**: the Workload names an operator-owned `RailwayPublishTarget` (the allowlist), and the Composition composes the endpoint Secret and the `Variable` once the target lists the namespace and the variable name and the Ingress Object is Ready; nothing has been run against the Railway API, and the live write was not part of the 2026-12-05 run: it needs a target Railway service from the user ([Publish an endpoint to Railway](platform/publish-to-railway.md), [The Workload API](architecture/control-plane.md#the-workload-api), [Terraform concepts](architecture/terraform-concepts.md), [2026-12-04 report](reports/2026-12-04.md)). The three kinds have user pages under [Platform APIs](platform/overview.md) since 2026-12-05. |
| Package publishing | No xpkg or image has been pushed to a registry yet. CI workflows exist from the Upjet template but have not been exercised for a release. |

## Decisions

1. **0.6.2 + patch, or 0.6.3 + rebased patch.** Resolved for Phase 2 (2026-11-21): stay on 0.6.2 +
   patch. 0.6.3 reshapes `railway_service` (adds `start_command`, health check, restart policy, build
   settings, updatable regions) and adds `target_port` to `railway_service_domain`; none of that is
   needed to host the control plane (image, volume, TCP proxy, env vars). Revisit when a Railway
   service needs those fields or when upstream merges the not-found fix. Moving means rebasing
   `hack/upstream/0001-*.patch`, regenerating, and re-reviewing the `Service` schema.
2. **Railway plan and sizing.** Resolved by use (2026-11-25): the service runs in the user's Pro
   workspace, project `do-k8-crossplane-control-plane` (created 2026-08-27 for Phase 1 and reused),
   with the plan's 24 GB / 24 vCPU limit and a 50 GB volume; idle usage is about 0.9 GB. A smaller
   explicit limit is a later tuning question.
3. Registry for the xpkg and control-plane image (ghcr.io assumed).
4. **Where the control plane lives.** Resolved 2026-11-21: in this repository
   (`cluster/images/control-plane/`), merged from the `phase-1/control-plane-image` branch. A
   Railway service can build from a subdirectory, so a separate repository is not needed for
   Phase 2; revisit only if the control plane becomes a product on its own.

## Phases

### Phase 1: control-plane image. Done

A single container running etcd, kube-apiserver, kube-controller-manager (node-independent
controllers only), Crossplane core and this provider as supervised processes. Proven natively,
17 checks at the time (16 before the namespaced-CRD count, 21 after B1 added state-root and
identity checks), including restart on persisted etcd data; re-verified on `main` 2026-11-21.
`hack/native-cluster.sh` is also the way to run the full stack in an environment without Docker,
such as the current codespace. The [Phase 1 review](reports/phase-1-review.md) records what
was verified, what the review found, and what Phase 2 must fix before deploying (B1 to B5: PKI on
the volume, volume ownership, secrets encryption and audit, token handling, etcd quota).

### Phase 2: deploy to Railway. Done

Service from the image, one volume mounted at `CONTROL_PLANE_STATE_DIR` (etcd data, PKI and `VERSION` stamp;
B1, done 2026-11-21 in PR #5; ownership of that volume handled by the image itself, B2, done
2026-11-22 in PR #6; Secrets at rest, audit and credential lifetimes, B3, done 2026-11-22 in PR #7;
the Railway token out of every component's environment, B4, done 2026-11-22 in PR #8, its character
set widened 2026-11-25 after the first deploy refused a post-incident token; etcd quota,
snapshots and GOMEMLIMIT, B5, done 2026-11-22 in PR #9; etcd client authentication, the B3 leftover,
done 2026-11-22 in PR #10), TCP proxy on 6443, env vars for the Railway token, `CONTROL_PLANE_ENCRYPTION_KEY`
and API-server credential material. Nothing from the Phase 1 review blocks the first deploy any
more; the procedure is [Deploy the control plane to Railway](getting-started/deploy-to-railway.md),
and since PR #12 the service configures its own endpoint from Railway's variables. **Deployed
2026-11-25 and the `Project` smoke test passed over the internet**, which was the exit criterion; the
day needed two fixes, the Dockerfile for Railway's validator (PR #13) and the B4 token character set
for Railway's post-incident tokens (PR #14). Details in the [2026-11-25 report](reports/2026-11-25.md).
The service was connected to the GitHub repository on 2026-12-09 (deployment `098e8aa2` of `main`;
procedure in [Later deploys](getting-started/deploy-to-railway.md#later-deploys), where Wait for
CI and the watch paths are still the owner's to set); merges deploy from GitHub since Railway's
GitHub App was given access to the repository the same day (deployment `04c9c5ec` of `e8f80e0`).
Every `CP_` setting became `CONTROL_PLANE_` on 2026-12-09; the live service was renamed that day
and the old spelling is no longer read
([Setting names](getting-started/deploy-to-railway.md#setting-names-control_plane_-formerly-cp_)).
Still open from this phase: revisiting Railway's Infrastructure as Code once its reference covers the TCP proxy
and the Dockerfile path. Publishing the deploy as a Railway template is **deferred until Phase 3 is
built and tested** (decided 2026-11-25): a template named for Kubernetes clusters must deliver them,
and the series will be one template per platform, the first being the Railway-provider-only plane. Consider
provisioning the service with this provider once it exists. First spike of Phase 3: a composition
function as a supervised process, since every XRD depends on it.

### Phase 3: first cloud and the workload catalogue. Under way

Decided 2026-11-26. In order:

1. **Composition functions as supervised processes.** Done 2026-11-26, on the harness and on
   Railway. Every Composition needs one, and a function is a gRPC server that must serve a
   certificate signed by Crossplane's root CA, in a plane with no pods to run it in; the plane
   runs `function-go-templating` and `function-auto-ready` as supervised processes and a
   Composition pipeline through them composed an object on the live plane. Design and limits in
   [Composition functions](architecture/control-plane.md#composition-functions); the runs and the
   numbers in the [2026-11-26 report](reports/2026-11-26.md). `function-kcl` was not needed; keep
   the count low, each is a process.
2. **DigitalOcean.** Proven live 2026-12-05: providers, XRD and Composition built and proven on the
   harness 2026-11-28, and a real DOKS cluster created and deleted from the Railway-hosted plane on
   2026-12-05 (below). The DigitalOcean provider as
   another supervised process (`crossplane-contrib/provider-upjet-digitalocean` v1.0.2, chosen on
   2026-11-28 because the hand-written `provider-digitalocean` is archived), a `KubernetesCluster`
   XRD with a DOKS Composition, a real cluster provisioned, its kubeconfig read back into the Secret
   named by `spec.connectionSecretName` (written by the DigitalOcean provider, which the
   Composition points there, since a Crossplane 2.x namespaced XR publishes no connection
   Secret), and from that Secret a per-cluster
   `ProviderConfig` for provider-kubernetes and provider-helm, which also join the plane as
   supervised processes. On the harness, with a fake token, `verify` passes 113 checks: the three
   providers run, the XR renders into a DOKS `Cluster` whose `writeConnectionSecretToRef` names the
   kubeconfig Secret, and the provider runs Terraform until the DigitalOcean API refuses the token.
   The live proof ran on 2026-12-05, after the sealed `DIGITALOCEAN_TOKEN` was set on the Railway
   service, `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` was set to 100 (ten components now) and `main`
   `5d26702` was deployed with no drain warning. One `KubernetesCluster` in `sfo3`, `s-1vcpu-2gb`,
   one node, was Ready about 7 minutes after DigitalOcean accepted the create; its node ran
   Kubernetes v1.37.2; a kubeconfig from the provider-written Secret listed the node; `Object`s and
   a `Release` went through the two per-cluster `ProviderConfig`s (item 3); 11 seconds after the
   delete the composed Cluster, the Secret and both `ProviderConfig`s were gone from the plane, and
   the cluster's API endpoint stopped answering (DigitalOcean's side was not checked). The
   estimated cost from list prices is under $0.05, under the $1 ceiling; it was not read from the
   bill. What the run found:
   - **A bug with `version: latest`.** The fix was applied to the live plane by hand during the
     run and seen working on the running cluster. It was merged as `9153a8d` (PR #28) and deployed
     on 2026-12-05 (deployment `b90be3d3`). A create from scratch with it was run on 2026-12-06:
     the version resolved to `1.37.2-do.0` and no upgrade loop was observed in about 20 minutes
     ([KubernetesCluster, The version field](platform/kubernetescluster.md#the-version-field)).
   - **The token scopes in the runbook were not enough.** The create also needs `tag:create`; the
     current set is in the
     [runbook](getting-started/deploy-to-railway.md#the-digitalocean-tokens-scopes).
   - **Still open:** the refresh of the cluster's 7-day credentials has not been observed, and the
     user checks the DigitalOcean dashboard for leftover load balancers and volumes (the token
     cannot list them).

   Design and limits in [Cloud and target-cluster
   providers](architecture/control-plane.md#cloud-and-target-cluster-providers); how to use it in
   [KubernetesCluster](platform/kubernetescluster.md); the runs in the
   [2026-11-28 report](reports/2026-11-28.md) and the [2026-12-05 report](reports/2026-12-05.md).
3. **The `Workload` XRD with presets.** Built and proven on the harness 2026-11-29 (`hermes`,
   `helm` and `manifests` render; `manifests` and `hermes` applied onto the plane itself), and the
   `helm` and `hermes` presets proven live on 2026-12-05 on the cluster of item 2: ingress-nginx
   through `helm` was Ready in 42 seconds, and the Hermes agent answered over HTTPS through the
   Ingress (`/health` 200, `/v1/models` 401 without the bearer key and 200 with it). The run found that the
   hermes container crash-looped with all capabilities dropped. The fix, five capabilities added
   back, was applied to the live plane by hand during the run, merged as `9153a8d` (PR #28) and
   deployed on 2026-12-05 (deployment `b90be3d3`)
   ([Workload, Security notes](platform/workload.md#security-notes-for-hermes)). The `manifests`
   preset ran on DOKS once, on 2026-12-06 (one Deployment of two pods;
   [report](reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)). Not proven live:
   a real model call, `readOnlyRootFilesystem`. The usage findings (the default `resources` do not fit
   `s-1vcpu-2gb`, a trailing newline in the Secret, late Secret updates, deletion order) are on
   the [Workload](platform/workload.md) page; the run is in the
   [2026-12-05 report](reports/2026-12-05.md). Design in [The Workload
   API](architecture/control-plane.md#the-workload-api), the contract in
   `cluster/compositions/workload/README.md`, the runs in the [2026-11-29 report](reports/2026-11-29.md).
   As built: one Composition, `workload-presets`, branches on `spec.preset` (no selector on the XR),
   and the `KubernetesCluster` Composition composes the two per-cluster `ProviderConfig`s a
   `Workload` targets. The design as decided: one namespaced composite resource (Crossplane 2.x: used
   directly, no claim) instead of a `HermesAgent` XRD: `spec.clusterRef` names the
   `KubernetesCluster`, `spec.preset` picks a Composition (by label through
   `spec.crossplane.compositionSelector`, or by a function branching on the field), and the schema
   enforces one block per preset with CEL validation rules. Every preset renders to the same two kinds, provider-helm's `Release`
   and provider-kubernetes's `Object`, so a new preset is a new Composition, not an API change.
   - `hermes`, first: model-provider key, channel tokens, volume size, replicas; renders a
     Deployment, a PersistentVolumeClaim, a Service and an Ingress (the mount path `/opt/data`, the
     port 8642 and the image come from the Hermes Docker guidance and are confirmed in the preset
     spike, not before).
   - `helm`, custom: chart repository, name, version, values; one `Release`.
   - `manifests`, custom: a list of Kubernetes objects inline or by Git or OCI reference; one
     `Object` per manifest.
   - Guardrails for the custom presets from day one, since they apply arbitrary manifests with the
     target cluster's admin credentials: the namespace is written by the Composition, not taken from
     the manifest; a CEL deny list (no `hostPath`, no privileged containers, no cluster-scoped kinds
     without an explicit flag); a reduced-RBAC kubeconfig per workload when tenants differ from the
     operator.
   - `openclaw`, decided by the user on 2026-12-05: an
     [OpenClaw](https://github.com/openclaw/openclaw) Gateway, a self-hosted AI agent gateway, as
     another ready-to-go workload. **Merged on 2026-12-06 as `6260da7` (PR #30) and deployed to
     Railway the same day (deployment `a654c8c5`); proven live on DOKS on 2026-12-05 from the
     branch's build (start-up, endpoint, Control UI page; no model call).** No Workload has been
     created from the merged image yet. It follows OpenClaw's own Kubernetes manifests: one
     pod, a 10Gi state volume, port 18789, a ConfigMap that seeds the configuration on first boot
     only, non-root uid 1000 with a read-only root filesystem and no capabilities. The image is
     pinned to `ghcr.io/openclaw/openclaw:2026.11.10-slim`; the reason for that tag is in
     [The openclaw preset](../cluster/compositions/workload/README.md#the-openclaw-preset) of the
     Composition README. `host` requires `tlsSecretName` and `trustedProxies`, and both `host`
     and `trustedProxies` are fixed at creation
     ([Workload](platform/workload.md#openclaw) has the rules). The default requests (250m CPU,
     512Mi) did not fit one `s-1vcpu-2gb` node on the live run: the pod was evicted for memory,
     and it ran on one `s-2vcpu-4gb` node. What is and is not proven is
     under [What is proven for openclaw](platform/workload.md#what-is-proven-for-openclaw).
     Publishing (item 4) stays `hermes`-only; extending it to `openclaw` is a possible follow-up,
     not decided. How to use it is on the [Workload](platform/workload.md#openclaw) page; the
     sessions are in the 2026-12-05 report:
     [Session 4](reports/2026-12-05.md#session-4-2026-12-05-duplicate-test-and-the-openclaw-preset)
     (the build) and
     [Session 5](reports/2026-12-05.md#session-5-2026-12-05-openclaw-live-proof-on-doks) (the
     live run); the merge and the deploy are in the [2026-12-06 report](reports/2026-12-06.md).
     Open after the live run:
     - Decide the default memory request. The Gateway used about 1.2 GiB idle against a request
       of 512Mi. The architecture reviewer of the second re-review recommends a request of 1Gi
       with the limit kept at 2Gi, as a deliberate difference from OpenClaw's manifest. It is
       the user's decision.
     - Decide whether `spec.preset` should be immutable. Switching the preset away and back is
       expected to recreate the objects (not run), which goes around the fixed `host` and
       `trustedProxies`.
     - A way to change the proxy list or `host` without recreating the Workload (reseed on
       change). Today the only repair for a stale proxy list is to recreate the Workload, which
       deletes its volume claim. Not designed.
     - A NetworkPolicy for the Gateway. Not designed.
     - Tighten the `trustedProxies` shape check: it still admits IPv6 ranges that cover
       IPv4-mapped addresses (for example `::/16`), and the rule message still says "pod
       addresses".
     - Still not proven: a model call, the gateway token on the WebSocket protocol, the Control
       UI in a browser, the variant without `host`, memory over a long run.
   - `spec.hermes.contextBundle`, an optional block of the `hermes` preset: the pod fetches the
     agent's identity files at start from an HTTPS server. How to use it is under
     [The context bundle](platform/workload.md#the-context-bundle); the mechanism, and why it was
     chosen, is in [The Workload API](architecture/control-plane.md#the-workload-api).
     - **First form, with a token copied from a Secret: merged on 2026-12-16 as PR #51
       (`4cc3c54`) and deployed on 2026-12-16 (deployment `7d30cc5d`, `control plane UP`, booted
       wrapped)** ([2026-12-16 report](reports/2026-12-16.md)). Harness-proven only, and nobody
       has used it. Replaced on the plane on Railway by the next entry on 2026-12-18.
     - **Second form, with the pod's own identity: merged on 2026-12-18 as PR #52 (`4d654c6`)
       and deployed the same day (deployment `41801c7a`, `control plane UP`, booted wrapped).**
       Built on 2026-12-17, replacing the first form fully; the owner decided it before anyone
       used the first form. The block keeps one field, `url`; the token Secret is gone, and the
       bundle's server checks a 10-minute token with the target cluster's public keys. The first
       commit, `04ad60a`, passed the harness (454 PASS, 0 FAIL, 6 SKIP;
       [Session 2 of the 2026-12-17 report](reports/2026-12-17.md#session-2-2026-12-17-the-pod-identity-replaces-the-token)).
       The fix round adds three refusals at admission; its harness result is in
       [Session 3](reports/2026-12-17.md#session-3-2026-12-17-the-review-and-fix-round-of-pr-52).
     - **The identity itself was checked live on one DOKS cluster on 2026-12-17**, with a probe
       pod: its token verified with only the cluster's public keys, and a wrong audience, another
       subject, an edited token and an expired one (the checker's clock moved past `exp`)
       were rejected ([Session 1](reports/2026-12-17.md#session-1-2026-12-17-the-live-identity-check)).
     - **Proven live on 2026-12-19 against a real bundle server** (Theurgy's development
       environment), on the cluster `hermes-soul-test` (`nyc3`, one `s-1vcpu-2gb` node, created
       2026-12-18): a `hermes` Workload fetched all four files with HTTP 200 on the first attempt
       and reached `Ready=True` about 4.5 minutes after it was applied. The agent idled at about
       9m CPU and 259 MiB, and its start was held back by the 250m CPU limit. The model key was a
       placeholder, so no model call was made. The Workload was deleted the same day; the cluster
       was kept running for the work below ([2026-12-18 report](reports/2026-12-18.md),
       [2026-12-19 report](reports/2026-12-19.md)).
     - **Found on 2026-12-19: a refused fetch does not stop an agent that has files on its
       volume.** With the soul disabled on the server, a restarted pod got 404 (and, after the
       server changed its code for a deliberate refusal, 403), kept the files of the earlier
       fetch, started, and the Workload stayed `Ready=True`. This is the designed behaviour for
       an outage, and the wrong one for a refusal. A change that keeps the agent from starting
       after a 403 was built in PR #55 (item 1 of the list below; harness-proven, not run on a
       real cluster). PR #55 was merged on 2026-12-25 as `9486ff8` and deployed as `8e7686bd`.
     - **Still unproven:** whether Hermes reads the files; a key rotation of a DOKS cluster; a
       model call.
   - **Theurgy as the client of the plane. Agreed with the owner and the Theurgy session on
     2026-12-18 and 2026-12-19; nothing below is built, except the two parts of item 1 marked
     as built in PR #55.** The plane takes schemas from its client and reports state; names,
     hostnames, who may open an agent and every third-party API stay with the client.
     DigitalOcean, Railway and what runs inside a cluster are the plane's side. No secret of the
     client goes to the plane or its clusters. One customer per cluster.
     1. **A limited credential and what travels with it.**
        - A credential for the client: create, read and delete Workloads of the `hermes` preset
          in one namespace, create and delete (never read) the Workload's env Secret, read
          `KubernetesCluster` objects in that namespace. Revocable, with an expiry. Today the
          only deploy credential is the plane-wide applier, which is not handed out.
        - The fetch: do not start the agent on HTTP 403. **Built in PR #55 (harness-proven, not
          run on a real cluster; the harness result is in the
          [2026-12-23 report](reports/2026-12-23.md)); merged on 2026-12-25 as `9486ff8` and
          deployed as `8e7686bd`.** The init container stops at the first 403 and fails, even with files of an
          earlier fetch from the same URL on the volume; it deletes nothing, the pod waits in
          `Init`, and the agent starts once a fetch succeeds. The refusal is remembered for the
          life of the pod: a later try in the same pod that fails for another reason does not
          start the agent either. A new pod remembers nothing, and after a refusal an outage
          keeps the agent down until a fetch succeeds or the pod is replaced. An agent that is
          already running is not stopped until its pod restarts. Without a remembered refusal,
          429 and 5xx are treated like a timeout (keep the files, start), which is the existing
          behaviour, unchanged. Still open: report a failed fetch as a condition with a reason.
        - A dedicated restart control on the Workload that keeps the volume. Today a plain
          restart needs admin access to the target cluster (a pod-template change also
          replaces the pod; not run).
        - `API_SERVER_KEY` generated by the plane (not built); a CPU limit separate from the
          request. **The CPU limit was built in the same PR #55 (harness-proven for the unset
          case and a larger value, not run on a real cluster); merged and deployed with it:** the
          optional `spec.hermes.resources.cpuLimit`, which unset equals `resources.cpu`, now
          the request.
        - On `KubernetesCluster` status: the load balancer address (the cluster's DigitalOcean
          ID is already there, as `status.clusterId`); later the token issuer and the public
          keys, which are sent by hand today.
     2. **Guards against losing a volume by accident. Asked for by the owner on 2026-12-19.**
        Today deleting a Workload deletes its volume within about 90 seconds, with no backup and
        no confirmation in the plane, and deleting a cluster deletes every volume in it.
        - A "stopped" setting on the Workload: the agent stops, the volume stays, and it can be
          started again. It also lets the client stop a running agent whose soul was disabled.
        - A two-step delete: the plane refuses to delete a Workload that was not first marked for
          deletion in a separate change.
        - Keeping the volume after a delete, removed later by hand or after a grace period.
          Re-attaching a kept volume to a new agent is not designed.
        - Backups of agent volumes to DigitalOcean Spaces, beside the off-volume copies of the
          plane's own state. Not designed.
     3. **A public address per agent, behind a sign-in. First in the order since 2026-12-20**
        (the owner): the Webapp reached through the client's website, the load balancer and
        ingress beside it, the Cloudflare domain last; items 1 and 2 follow. Background, findings and
        sources are on [A public address for an agent](architecture/public-address.md).
        **The sign-in proxy, `spec.access`, was built on a branch on 2026-12-29:
        harness-proven (531 PASS, 0 FAIL, 7 SKIP), not merged, not deployed, not run on a real cluster.**
        The rest of this item is not built.
        - Behind the address runs the Hermes Webapp, not the deprecated dashboard: on 2026-12-19
          Hermes v0.23.4 served it on `127.0.0.1:9120` as the unprivileged `hermes` user once
          `webapp.enabled` was set by hand.
        - The sign-in. **Decided by the owner on 2026-12-29:** sign-in carries over from the
          client's website, which becomes a standard OpenID Connect provider, and the plane
          holds no authentication code of its own. **Withdrawn:** the design agreed on
          2026-12-18, a second container in the agent's pod that admits only requests carrying
          a short-lived token signed by the client (never built), and Hermes's own OpenID
          Connect sign-in as the door (probed on 2026-12-21; read on 2026-12-29: it cannot
          require a claim and leaves eight API paths open). Password sign-in stays on the one test agent only.
          Probed on 2026-12-29 ([report](reports/2026-12-29.md)): oauth2-proxy in front of the
          Webapp completed a sign-in with PKCE and no client secret against a test issuer; a
          refresh was not tested. **Built the same day on a branch, as the optional
          `spec.access` block of the `hermes` preset:** oauth2-proxy v7.15.6 as a second
          container in the agent's pod, the Webapp on loopback behind it, a second Service port
          and a second Ingress for the address. The token that Hermes accepts and the proxy's
          cookie secret are generated inside the pod at every start and are never stored by
          the plane. Harness-proven only: the harness has no kubelet, so it shows the
          validation rules, the rendered objects, the status and the init container's script
          run on the harness host, not a pod. The client agreed on 2026-12-29 to one public
          client per agent with PKCE (S256) and no secret, the redirect address
          `https://<access.host>/oauth2/callback` registered for exact match, and one sign-in.
          Its provider is not built, and nothing is built or tested against its issuer until
          it sends the address. How to use the block and what is not proven are under
          [The sign-in proxy](platform/workload.md#the-sign-in-proxy).
        - To build: the `spec.access` block is built on a branch (above), not merged. What
          remains: a run on a real cluster, the refresh tests, the client's provider, the
          ingress or gateway controller, the load balancer type and the agents domain name.
        - An ingress controller and a load balancer in each cluster. ingress-nginx, used in the
          live proof of 2026-12-05, is retired upstream, so another controller has to be chosen.
          The load balancer costs 12 USD a month for the HTTP type or 15 USD for the network
          type, which is DigitalOcean's default on the cluster's Kubernetes version (read in
          its documentation on 2026-12-20, not run).
        - The address design proposed by the client on 2026-12-20 and agreed in outline:
          hostnames one level deep with Cloudflare's proxy on, one origin certificate as the
          cluster's default, and a load balancer closed to all but Cloudflare's ranges; a
          customer's own domain and certificate stay possible per Workload. It replaces one
          certificate per hostname by the HTTP challenge. DNS stays with the client.
        - Before any customer: a field that ends open sessions, a NetworkPolicy proven on a real
          cluster, the agent without root, and disk and process limits. Everyone who signs in
          acts as the agent's owner, with a terminal in its container.
   - Optional later: a thin `HermesAgent` XRD that composes a `Workload` with `preset: hermes`, so
     both front doors exist on one implementation.
   The same model applies to `KubernetesCluster`: a namespaced composite resource, no claim.
4. **The endpoint written back** to the application's Railway service as a `Variable` through this
   provider, closing the loop described in the [Introduction](architecture/introduction.md).
   **PR #26 was merged on 2026-12-04 as `507cf02`; built 2026-12-02, fix round applied and
   harness-proven 2026-12-04.** How to use it is in
   [Publish an endpoint to Railway](platform/publish-to-railway.md). The first
   review returned CHANGES REQUESTED, and the design changed after the
   [Terraform concepts review](architecture/terraform-concepts.md). The `Workload`'s optional
   `spec.publish.railway` names a `RailwayPublishTarget` with `targetRef.name` and carries no
   Railway ID. The target is a cluster-scoped object the operator owns: the pre-existing service
   and environment (the plane creates neither), the exact variable names that may be written there
   and the namespaces allowed to use it, where an empty or absent list means nobody. The
   Composition reads it through function-go-templating's `ExtraResources`, computes the URL from
   the spec, waits for the composed Ingress Object to be Ready, and composes a Secret and a
   `Variable` named `railway-publish-<target>-<variable>-<hash>` only when the namespace and the
   variable name are listed (a CEL rule requires the hermes preset with host and TLS). The verdict
   is in `status.publish` and a `Published` condition. A revoked grant freezes the variable instead
   of deleting it, and a second Workload in the same namespace publishing the same variable is
   refused ([The Workload API](architecture/control-plane.md#the-workload-api)). Nothing is proven
   live and nothing was run against the Railway API: no variable has been written to Railway yet,
   and the takeover of an existing variable and the redeploy on every write are from reading the
   upstream provider source. The contract is in `cluster/compositions/workload/README.md`
   ("Publishing the endpoint to Railway") and `cluster/compositions/railwaypublishtarget/README.md`;
   the runs are in the [2026-12-04 report](reports/2026-12-04.md), the first build in the
   [2026-12-02 report](reports/2026-12-02.md).

Two follow-ups were decided on 2026-12-04 from the same review, in this order, now that PR #26 is
merged:

- **Off-volume copies of the etcd snapshots.** The supervisor snapshots etcd every maintenance pass
  and keeps two, on the same volume as etcd, so losing the volume loses the record and its
  snapshots together. A copy that survives the volume is the equivalent of Terraform's remote
  backend. Its own change, in the Images and Harness domains. **Destination decided by the owner
  on 2026-12-14 and 2026-12-15: DigitalOcean Spaces; not built.** The copy holds the etcd snapshot
  and `pki.sealed`. The plane writes it with a Spaces key limited to that one bucket and separate
  from `DIGITALOCEAN_TOKEN`. The encryption key and the wrap key are not in it: the owner holds
  them outside Railway, so the bucket alone restores nothing. **It has to be built, and a restore
  drilled, before the first user's cluster exists.**
- **A rendered diff in CI.** Run `crossplane render` for Composition changes and post the rendered
  diff on the PR, so a person reads the effect of a Composition change before it merges. Not
  verified yet.

Decided by the owner on 2026-12-17, planned, nothing of it built:

- **One cluster per customer.** Each customer's agents run on a `KubernetesCluster` of their own.
  The off-volume backup above comes first.
- **Plans.** Customers will later choose a plan for the size of their cluster. Testing starts with
  the smallest cluster.
- **Autoscaling in `KubernetesCluster`.** A minimum and a maximum number of nodes. Today the
  API has only the fixed `nodeCount`; the DigitalOcean provider already has
  `autoScale`, `minNodes` and `maxNodes` on the node pool. To check first: what a change of
  `nodeSize` does to an existing cluster. It has not been checked, and a plan change may need it.

Done when a `Workload` with `preset: hermes` on a provisioned DOKS cluster answers on the cluster's
ingress, and a `helm` or `manifests` workload lands beside it. The hermes Ingress needs an ingress
controller on the cluster, which a `helm` Workload installing ingress-nginx provides, so the live
proof of items 2 and 3 was one sequence, run on 2026-12-05: the `KubernetesCluster`, then a `helm`
Workload (ingress-nginx), then a `hermes` Workload with a Secret, a host and a `tlsSecretName`
(a self-signed certificate). The `hermes` half of that criterion is met; a `manifests` workload ran
on DOKS on 2026-12-06 (two pods of a pause image), and the agent made no model call. Item 4 writes that endpoint back through a
`RailwayPublishTarget` naming the application's service, but the endpoint is only account-protected
once the OIDC gateway in front of Hermes exists (still unbuilt): until then the published URL is
public, and the agent's bearer token is what authenticates a caller. The per-platform Railway
templates follow this phase (see Phase 2). Item 1 was kicked off from the handoff
`.claude/handoff/phase-3-functions-spike.md`; item 2 starts from
`.claude/handoff/phase-3-digitalocean.md`.

Decided by the user on 2026-12-05, with the shape of the second part decided on 2026-12-06. It is
not one of the four Phase 3 items above and does not change the phase's done-when. Both parts were
merged on 2026-12-06, and `main` `d0b4f68`, which carries both, was deployed to Railway the same
day (deployment `21e070ea`). Both parts were used with one real DOKS cluster on the live plane
later that day (the live check below). A third part, a dashboard endpoint inside the control
plane, was merged on 2026-12-07 as `99fd1a2` and deployed to Railway the same day (deployment
`3b54f47f`):

- **A monitoring aid for the admin.** For the admin only, organised by user, with one plane
  namespace per user. It has two parts, which ship as separate changes.
  - **Printer columns on `kubectl get` for `KubernetesCluster` and `Workload`. Merged on
    2026-12-06 as `666efd6`
    ([PR #32](https://github.com/brezzy1337/provider-upjet-railway/pull/32)) and deployed to
    Railway the same day (deployment `21e070ea`, from `main` `d0b4f68`); harness-proven (`verify`
    233 PASS, 0 FAIL, 2 SKIP with the fake tokens), and the column lists read back from the two
    CRDs of the live plane; seen with the values of one real cluster on 2026-12-06.** The wide
    table's printed order was observed in that run. The columns are listed on the
    platform pages ([KubernetesCluster](platform/kubernetescluster.md#kubectl-columns),
    [Workload](platform/workload.md#kubectl-columns)); the records are in the 2026-12-06 report
    ([Session 2](reports/2026-12-06.md#session-2-2026-12-06-kubectl-printer-columns),
    [Session 4](reports/2026-12-06.md#session-4-2026-12-06-deploy-of-main-and-read-back)).
  - **An admin dashboard. Merged on 2026-12-06 as `d0b4f68`
    ([PR #34](https://github.com/brezzy1337/provider-upjet-railway/pull/34)); harness-proven, and
    run twice against the live Railway-hosted plane on 2026-12-06: once empty (an empty page),
    once with one real DOKS cluster (two `Running` pod rows); no failure reason seen against a
    real failing cluster (2026-12-10: a refused cluster showed "Ready False, Synced True" with no
    reason).** Its form
    was decided by the user on 2026-12-06: a generated static page, written by the script
    `hack/admin-dashboard.sh` from the plane's admin kubeconfig (a read-only identity since 2026-12-09), with no second Railway service
    and no deploy of its own. It was unauthenticated, with no new credential, until 2026-12-07, when the
    owner added a public URL behind one shared password
    ([Public URL](platform/admin-dashboard.md#public-url)). A live service for other people is
    deferred until someone other than the admin needs it, because the credential it would hold
    reads cluster-admin kubeconfigs. Not decided: per-cluster metrics. How to run it, what the
    page shows, the security notes and what is and is not proven are on the
    [Admin dashboard](platform/admin-dashboard.md) page; the records are in the 2026-12-06 report
    ([Session 3](reports/2026-12-06.md#session-3-2026-12-06-admin-dashboard-script),
    [Session 4](reports/2026-12-06.md#session-4-2026-12-06-deploy-of-main-and-read-back)).
  - **The live check on one DigitalOcean test cluster. Done on 2026-12-06.** One
    `KubernetesCluster` in `sfo3` (`s-1vcpu-2gb`, one node) and one `manifests` Workload were
    Ready within about 8 minutes; the columns showed real values, the dashboard script showed two
    `Running` pods, and everything was deleted again after about 20 minutes, well under the $1
    ceiling. DigitalOcean's own side cannot be read from the plane; the user was asked to check
    the DigitalOcean dashboard. The record is
    [Session 5](reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean) of the
    2026-12-06 report.
  - **A dashboard endpoint inside the control plane. Merged on 2026-12-07 as `99fd1a2`
    ([PR #36](https://github.com/brezzy1337/provider-upjet-railway/pull/36)) and deployed to
    Railway the same day (deployment `3b54f47f`); harness-proven (`verify` 256 PASS, 0 FAIL,
    2 SKIP with the fake tokens), and the page fetched from the live plane through the SSH port
    forward on 2026-12-07, when that plane was empty (the empty page), and on 2026-12-10 the page,
    read from the loopback listener, showed a real DOKS cluster, a `hermes` Workload and its pod
    ([Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).**
    The user asked
    for a web endpoint and first chose the option without a public address: the supervisor reruns
    the script on a timer and serves the page on the container's loopback address (port 8096), and
    the admin reaches it with an SSH port forward. On 2026-12-07 the owner reversed that half of
    the decision: the same server also gets a public Railway URL behind HTTP Basic auth (user
    `admin`, one password set as a service variable, TLS terminated at Railway's edge), on a
    second listener. That public listener came with
    [PR #38](https://github.com/brezzy1337/provider-upjet-railway/pull/38), merged as `cf50ed6` and
    deployed as `0f0ce77b` on 2026-12-08; the public URL is **proven live since 2026-12-09**
    (deployment `8347d055`: 200 on `/healthz`, 401 without credentials, the owner signed in from a
    browser); the loopback listener and the SSH port forward are unchanged. What is and is not
    proven is listed once, under
    [What is proven for the endpoint](platform/admin-dashboard.md#what-is-proven-for-the-endpoint).
    The full statement is on the
    [Admin dashboard](platform/admin-dashboard.md#from-the-control-plane-over-ssh) page, with the
    public listener under [Public URL](platform/admin-dashboard.md#public-url); the record of the
    build is
    [Session 6](reports/2026-12-06.md#session-6-2026-12-06-dashboard-endpoint-inside-the-control-plane)
    of the 2026-12-06 report, and the 2026-12-07 report has the review and its fix round
    ([Session 1](reports/2026-12-07.md#session-1-2026-12-07-review-and-fix-round-of-pr-36)), the
    merge, the deploy and the SSH proof
    ([Session 2](reports/2026-12-07.md#session-2-2026-12-07-merge-deploy-and-ssh-proof-of-pr-36)),
    and the public URL ([Session 3](reports/2026-12-07.md#session-3-2026-12-07-public-url-for-the-admin-dashboard));
    the review and fix round of PR #38 are in the
    [2026-12-08 report](reports/2026-12-08.md#session-1-2026-12-08-review-and-fix-round-of-pr-38).
  - **Decided 2026-12-09:** the generator gets a read-only identity (merged and deployed, step 1
    below); the page moves to a Go collector writing a JSON snapshot
    and a static TypeScript UI compiled by esbuild used as a Go library (no npm), served by the
    existing server. The plane is to act like Terraform with its state in etcd on Railway: a
    `plan`/`apply` command over manifest files (ApplySets), one door (an admission rule so only an
    applier identity changes clusters and Workloads) and an off-volume snapshot backup. Order:
    identity, one door, plan/apply, the UI. The live check of the in-plane dashboard with one real
    cluster was run on 2026-12-10, in `nyc3` after DigitalOcean refused `sfo3` for capacity: the
    page, read from the
    loopback listener, showed the cluster, a `hermes` Workload and its pod
    ([Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
  - **Step 1, the read-only identity:** merged as `6cc60ea` (PR #42) and deployed on 2026-12-10
    (deployment `5a58f01e`).
  - **Step 2, the one door: merged as `7c0a52a` (PR #43) and deployed to Railway on 2026-12-10
    (deployment `1a1d8df0`: every component READY and the applier kubeconfig line in the boot
    log); built and harness-proven the same day; exercised on the live plane on 2026-12-10.** In
    that live test the door refused the admin's create and patch of a `KubernetesCluster` and its
    delete of a `Workload`, and the guard refused the applier's create of a `KubernetesCluster`
    in `default` and `crossplane-system` (all server-side dry runs), the
    applier's create in a namespace of its own was admitted, RBAC kept it from reading Secrets,
    and a namespace, a `KubernetesCluster`, a Secret and a `hermes` `Workload` were then written
    through it
    ([Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
    A ValidatingAdmissionPolicy lets only the applier kubeconfig `kubeconfig-applier` (and
    the plane's own controllers) change `KubernetesCluster`s and `Workload`s. The applier is not
    cluster-admin: its Secrets are write-only, it only reads `RailwayPublishTarget`s, and a guard,
    applied before its RBAC, keeps it out of the plane's own and the system namespaces.
    `CONTROL_PLANE_ONE_DOOR=false` is the recovery switch (driven on the harness, not through a
    real restart and not on Railway). Native harness 348 PASS, 0 FAIL, 2 SKIP at the PR's last
    run (289 before the PR). See
    [The one door](architecture/control-plane.md#the-one-door), the runbook
    [The one door](getting-started/deploy-to-railway.md#the-one-door) and the
    [2026-12-10 report](reports/2026-12-10.md).
  - **Step 2b, the applier checked against the publish allowlist at admission: merged as
    `a88c2d5` (PR #45) and deployed to Railway on 2026-12-10 (deployment `d3c005b0`: `control
    plane UP` and `one door: enforced` in the boot log, with no publish allowlist note, so the
    policy was applied at boot); built and harness-proven the same day; still no refusal by the
    policy on the live plane, where no `RailwayPublishTarget` existed on 2026-12-10 (read with
    `kubectl get` that day; the live test of 2026-12-10 published nothing,
    [Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).**
    A third
    ValidatingAdmissionPolicy, `control-plane-applier-publish`, refuses the applier's create of a
    publishing `Workload`, or its change of `spec.publish`, when the `RailwayPublishTarget` it
    names exists and does not list the Workload's namespace or variable. It is early feedback, a
    second layer over the Composition's check, which remains the enforcing layer; being advisory,
    it has `failurePolicy: Ignore`. By the owner's
    decision at the review (2026-12-10), a policy that does not apply no longer withholds the
    applier's RBAC: the supervisor applies it best effort, with a `WARNING` and a note on the
    banner's `one door:` line when it fails. Native harness 390 PASS, 0 FAIL, 2 SKIP after the
    review fix round (348 before the branch). See [The applier](platform/applier.md), the concept
    pages [State and guardrails](concepts/state-and-guardrails.md) and
    [The publish allowlist](concepts/publish-allowlist.md), and the 2026-12-10 report,
    [Session 3](reports/2026-12-10.md#session-3-2026-12-10-the-applier-publish-allowlist),
    [Session 4](reports/2026-12-10.md#session-4-2026-12-10-merges-of-44-and-43-pr-45-review) and
    [Session 5](reports/2026-12-10.md#session-5-2026-12-10-pr-45-merged-concept-pages).
  - **The development pipeline's guard (not part of the plane): shipped on 2026-12-10 as
    `208f288` (PR #44).** Each agent's list of Bash commands is enforced by a hook, with its own
    tests and an `agent-guard` CI job. The record is in
    [Session 4](reports/2026-12-10.md#session-4-2026-12-10-merges-of-44-and-43-pr-45-review).
  - **Encryption at rest for every resource type: merged on 2026-12-14 as PR #47 (`2c1632c`)
    and deployed the same day (deployment `4738d45a`): the plane on Railway rewrote 492 objects
    across 258 resource types in 18 s with no failure and recorded coverage `all-v1`. An earlier
    deployment can no longer read the state root, so Railway's redeploy of an earlier deployment
    must not be used.** Next for this item, decided 2026-12-14: the plane's own keys under `pki/`
    are stored on the volume wrapped (encrypted) with a secret from a Railway service variable,
    so that a volume backup holds no working key. **Wrapped plane keys: merged on 2026-12-14 as
    PR #49 (`49455db`) and live on Railway the same day.** Railway deployed the merge as
    deployment `bf062314`, which booted unwrapped (the key was not set yet), the first run of
    the container image with this code. The owner then set the sealed `CONTROL_PLANE_PKI_KEY`,
    and deployment `85f81f59` wrapped the existing keys in place and reached `control plane UP`:
    the volume holds `pki.sealed` and nothing under `pki/`, and the kubeconfig exported before
    the wrap still works. **A deployment older than `bf062314` must not be redeployed without
    unwrapping first** (one boot of the current image with `CONTROL_PLANE_PKI_UNWRAP=true`): an
    older image refuses a wrapped state root. Deployment `6ee58059` (the merge of PR #50) was
    the first restart of the wrapped plane on Railway and came up wrapped. Not run on Railway:
    a rotation of the wrap key and the way back (both harness-proven), and a restore from a
    copied `pki.sealed` (not run anywhere)
    ([Session 3 of the 2026-12-14 report](reports/2026-12-14.md#session-3-2026-12-14-pr-49-merged-the-keys-wrapped-on-railway)).
    With the optional `CONTROL_PLANE_PKI_KEY` set, the volume holds the keys as one encrypted and
    authenticated file, `pki.sealed`; the first boot with the key wraps the existing keys in
    place, `CONTROL_PLANE_PKI_KEY_PREVIOUS` rotates the wrap key, and
    `CONTROL_PLANE_PKI_UNWRAP=true` is the way back. The mechanism and its limits are under
    **Wrapped plane keys** in
    [Secrets, audit and credential lifetimes](architecture/control-plane.md#secrets-audit-and-credential-lifetimes),
    the operator's steps in the runbook, under
    [Wrapped plane keys](getting-started/deploy-to-railway.md#wrapped-plane-keys), and the
    harness runs and the not-run list in
    [Session 2 of the 2026-12-14 report](reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys),
    the run on Railway in Session 3.
    A key split across two
    platforms was considered and set aside, because an unattended boot would fetch both halves
    with credentials Railway holds; a dedicated key service is the later step, with Phase 4.
    After that: an off-volume backup, a restore drill, and ageing out the volume
    backups from before the wrap, which still hold the keys as plain files
    ([Keys and credentials](concepts/keys-and-credentials.md) is the map of what exists). The encryption key covers every resource type
    except Events, Leases and two bookkeeping keys of the API server. A second stamp in the state
    root, `ENCRYPTION_SCOPE`, records the coverage, and an existing deployment rewrites its stored
    objects by itself on its first boot with the new image; a key rotation re-encrypts every
    object, not only Secrets. The rewrite took under 20 s on a fresh state root and about 35 to
    70 s on an installed one, on the harness (the 70 s end is one run made before the fix round). The fix round adds a recovery switch for a rewrite
    that cannot complete (`CONTROL_PLANE_ENCRYPTION_REWRITE=skip`), the refusal of a state root
    whose recorded coverage the image does not know, and the steps to take before the upgrade
    (a volume backup first: once a state root is rewritten, an earlier image cannot read it). The
    design and its limits are under
    [Secrets, audit and credential lifetimes](architecture/control-plane.md#secrets-audit-and-credential-lifetimes),
    the operator's steps in the runbook, under
    [Encryption at rest and key rotation](getting-started/deploy-to-railway.md#encryption-at-rest-and-key-rotation),
    and the runs, their figures and the list of what was not run in the
    [2026-12-13 report](reports/2026-12-13.md).
  - **Step 3, plan/apply: prerequisites found in the review of step 2.**
    - An ApplySet parent object the applier can read and patch, for example a ConfigMap in a
      dedicated namespace such as `control-plane-state`; not `default` or another system namespace;
      the applier's RBAC grants nothing on ConfigMaps today, and the guard would need extending if
      the parent were a guarded kind.
    - Secrets kept out of the pruned set, because the applier cannot list Secrets: Secrets are
      created imperatively, and the ApplySet carries the product kinds and the parent.
    - The off-volume snapshot backup, planned beside step 2 or 3, moves to step 3; it is not in
      step 2. Meanwhile, on 2026-12-10 the owner chose Railway's built-in volume backups and
      switched the schedule on in the Railway dashboard (owner-reported; Railway CLI 5.75.0 has
      no backup command, so it was not verified from a session). Its limits, from
      [Railway's documentation](https://docs.railway.com/volumes/backups) read that day: daily
      backups are kept 6 days, weekly 27, monthly 89, a restore goes into the same project and
      environment, and wiping the volume deletes all backups. It covers corruption and a bad
      deploy, not a wiped volume or a lost project or account. Still open: the copy outside
      Railway, whose destination and contents are decided (DigitalOcean Spaces, above, under
      "Off-volume copies of the etcd snapshots"), and an end-to-end restore
      ([Session 6](reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).

### Phase 4: more clouds

Decided 2026-11-26 to keep out of Phase 3: **EKS and GKE** as additional `KubernetesCluster`
Composition variants using the Upjet family providers (`provider-aws-eks`, `provider-aws-ec2`,
`provider-aws-iam`; `provider-gcp-container`, `provider-gcp-compute`), each with its own credentials
wired the way the Railway token is. The AWS family providers add a large CRD set to the API server
and the 2 to 4 GB memory budget the Architecture page names, so this waits until the DigitalOcean
path works end to end and the `Workload` catalogue is in use.

## Provider backlog

* Live-test `Service` and `Variable`; they exercise the patched not-found paths with real IDs.
* Hand-written `examples/` per kind (today only `examples-generated/` exists, and the generated
  `Variable` example still references an `upbound-system` namespace from the template).
* `uptest` end-to-end suite.
* Import support: per-resource `GetIDFn` so existing Railway objects can be adopted; see
  [External names and import](concepts/external-names.md).
* Standalone `railway_volume` and `railway_deployment` do not exist upstream; contribute them there,
  then regenerate.
* CI: build and push the xpkg and image to ghcr.io on tag.
* Refresh the 2026-08 handoff in `.claude/handoff/`; it describes an extraction to a separate
  repository that never happened.
