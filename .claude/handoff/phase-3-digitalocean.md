# Handoff: Phase 3, item 2 — DigitalOcean, the first cloud

_Written 2026-11-28 at the end of the session that shipped Phase 3 item 1 (PRs #19 to #22) and
deployed it to Railway. Paste the prompt below into a fresh session. Everything in it is stated as
of main `469bc22` plus this file's PR; verify before relying on it._

## The prompt

Continue provider-upjet-railway: Phase 3 item 2, DigitalOcean. Provision a real DOKS cluster from
the Railway-hosted control plane through a `KubernetesCluster` composite resource, and bring
provider-kubernetes and provider-helm onto the plane so the next item (the `Workload` XRD) has a
target.

Context (verify before relying on it): - Repo: brezzy1337/provider-upjet-railway, branch main. Read
CLAUDE.md (the Ship workflow, Sub-Agent Orchestration and Feature implementation sections are the
process), then docs/architecture/introduction.md (the map), docs/architecture/control-plane.md
(mechanics; the "Composition functions" section is how item 1 was done and is the pattern for every
further supervised process: a binary built from a pinned tag and commit into the image and the
harness, started by the supervisor with a readiness gate, a GOMEMLIMIT share, and harness checks),
docs/roadmap.md Phase 3 (item 2's text and the phase's done-when), docs/reports/2026-11-26.md
session 2 and docs/reports/2026-11-28.md (what shipped, the lessons, the open items), and the memory
directory (Railway facts, the live project, the functions lessons). - State: the control plane runs
on Railway in the pre-existing project `do-k8-crossplane-control-plane`, service `control-plane`,
environment `production`, region sfo, TCP proxy `ballast.proxy.rlwy.net:25942`; never create a
second project. The live deployment is `48536ea7` from main `0aa39c0` (14 s boot, drain window 70
s); the plane runs etcd, kube-apiserver, kube-controller-manager, Crossplane core 2.2.1
(`--package-runtime External`), function-go-templating v0.13.3, function-auto-ready v0.7.4 and
provider-upjet-railway as supervised processes. Phase 3 item 1 is done: a Composition pipeline
composes objects on the live plane (docs/reports/2026-11-28.md). The codespace is linked (`railway
link` done); the CLI needs `source "$HOME/.railway/env"` in every shell; an SSH key is registered
for `railway ssh` and `railway service files`. The exported kubeconfig is at
`.work/kubeconfig-external` (gitignored, issued 2026-11-25 for 90 days; re-download with
`railway service files download /var/lib/control-plane/kubeconfig-external .work/kubeconfig-external --overwrite`).
Secrets live sealed in the dashboard; never put them on a command line, never print
`railway variable list` values. - Environment: codespace on Alpine, no Docker, no Node.js, `sudo`
available. The native harness (`hack/native-cluster.sh build|up|verify|down|clean`) is the only
local test: 77 PASS, 0 FAIL, 2 SKIP on main with the simulated Railway proxy variables and the fake
token `fake_token-for-b4-test`; boot to `control plane UP` about 22 s. Boot it through
`hack/native-cluster-from-files.sh <keyfile> <railway-tokenfile> <digitalocean-tokenfile> up` in
the background (it exports `CONTROL_PLANE_ENCRYPTION_KEY`, `RAILWAY_TOKEN` and `DIGITALOCEAN_TOKEN` from the
three files; the third was added by PR #24, fake value `fake_do_token-for-item2-test`), then run
`verify` the same way; write the secret files in a separate command from the one that launches the harness, because `verify`
fails any process whose command line holds the token and the launching shell keeps its command line
for as long as it lives. A state root from an earlier session carries that session's encryption-key
fingerprint: `hack/native-cluster.sh clean` first, or the boot refuses. The default `verify` round
trip is hermetic (a composed ConfigMap); `VERIFY_LIVE_RAILWAY=1` adds the Railway `Project` path,
which creates and deletes a real project. The Railway build takes about 2 min from upload to
container start; deploy a committed tree with `railway up --service control-plane --detach --json`,
poll `railway deployment list --json`, read the boot log with `railway logs -d -n 600 <deployment
id>`; status `SUCCESS` means the container started, not that the plane is up. - Process:
`/code-todo` exists (PR #19, fixed in PR #21) and is how a change is built: it routes to
`implementer` sub-agents by the domain boundaries in CLAUDE.md, verifies, commits to a
`<type>/<slug>` branch, posts `DIFF_READY` to Slack and waits for a yes in the terminal; then `/ship
<summary> --slack-thread <ts>` runs preflight, PR, the lens panel, merge and notify in the same
Slack thread (#railway-upjet-provider). The first `implementer` dispatch of this session is also the
first real test of PR #21: its report must show a working shell (`go build`, `bash -n` on the three
scripts) and, if you ask it to touch `CLAUDE.md`, a refusal from the path-guard hook; if the shell
is still missing, stop and fix `.claude/agents/implementer.md` before anything else (the central
thread edits pipeline configuration, never an implementer). A session that ships something adds
`docs/reports/<date>.md` per its README (phase line "Part of Phase 3", no review yet) and updates
docs/roadmap.md when status changes. Anything that creates or deletes cloud resources, or spends
money beyond the existing Railway service, is a decision to bring to the user first: a DOKS cluster
bills by the hour from the moment it exists, and a DigitalOcean API token must come from the user
and go into the Railway dashboard as a sealed variable, never into the repo, a command line or a
log.

The todo, Phase 3 item 2 (proposed done-when, narrower than the roadmap's phase-level one: a
`KubernetesCluster` composite resource on the live plane yields a reachable DOKS cluster, its
kubeconfig lands in a connection Secret, and provider-kubernetes and provider-helm run on the plane
with a `ProviderConfig` built from that Secret; then the cluster is deleted and gone from
DigitalOcean): 1. Check the DigitalOcean provider before anything else:
`crossplane-contrib/provider-digitalocean` is a hand-written native provider, not an Upjet one;
confirm its maintenance status, latest tag, Crossplane 2.x compatibility (namespaced managed
resources, `ClusterProviderConfig`), whether it has a DOKS cluster resource that exposes the
kubeconfig as connection details, and how it reads credentials. If it is unmaintained or lacks DOKS,
the alternatives are an Upjet-generated DigitalOcean provider from the Terraform provider or the
upstream Upjet/community one; weigh them, write the comparison down, and bring the choice to the
user before building. Apply the 7-day release cooldown from CLAUDE.md, pin tag and commit, and note
that `dependency-auditor` covers only Go modules. 2. Build it into the image and the harness like
the functions: a build stage from the pinned tag with the commit asserted, the CRDs copied for the
supervisor to apply at boot, Dockerfile `ARG`s and Makefile pins, `hack/native-cluster.sh build`
cloning and building the same. No BuildKit cache mounts, no `VOLUME`. Mind the Go pin: the image's
`GO_VERSION` must satisfy every built module's `go` directive (`GOTOOLCHAIN=local`). 3. Supervise
it: a new step in `control-plane.sh` modelled on the provider's (`start_provider`), with its own
metrics port, a readiness gate on its metrics endpoint and controller gauges, a GOMEMLIMIT share
(keep the total at or under 100; the shares are documented in the Memory paragraph of the
architecture page), the component count and drain arithmetic updated, and the credentials written
like `write_railway_credentials` does: the token read once from the environment, validated by
character set, removed from the environment before any component starts, written into a Secret with
server-side apply and into a `ProviderConfig` (and the namespaced `ClusterProviderConfig` if the
provider has one). Ask the user for a dedicated DigitalOcean token with the narrowest scopes that
allow DOKS and an expiry; the harness runs with a fake token only, never a real one. Check whether
the provider binds a port on all interfaces by default (function-sdk-go did, on 8080) and whether
its CRDs are gated by ManagedResourceDefinitions in Crossplane 2.x. 4. The `KubernetesCluster` XRD
and its DOKS Composition: a namespaced composite resource (Crossplane 2.x, no claim) in a product
API group of the plane's own (not `harness.railway.crossplane.io`, which is the fixture group), with
the cloud-agnostic fields the introduction names (a provider, a region, a node size;
docs/architecture/introduction.md), a Composition pipeline through function-go-templating rendering
the DOKS cluster, function-auto-ready for readiness, and the cluster's kubeconfig propagated as the
composite's connection details. Prove it on the harness first with a hermetic check (the Composition
renders the right managed resource; readiness and the real cluster need credentials), then on the
live plane with the user's token. Do not create the cluster until the user has confirmed the token
is set, the region and node size, and an expected cost ceiling; then: cluster Ready, kubeconfig
Secret present, a `kubectl get nodes` against the new cluster succeeds, delete the composite at
once, and confirm the cluster is gone from DigitalOcean. Record the time and the cost. Never paste
kubeconfig contents, certificates or tokens from `kubectl` output into a report, the PR or Slack. 5.
provider-kubernetes and provider-helm as two more supervised processes (same pattern as step 3, same
pins discipline), with a `ProviderConfig` per cluster whose credentials point at the
`KubernetesCluster`'s connection Secret; prove it by applying one `Object` (a ConfigMap) and one
`Release` onto the new cluster from the plane. This is what item 3, the `Workload` XRD, builds on.
6. Record: the provider decision and its reasons, the new processes in the architecture page's table
and Memory paragraph, the harness checks, the roadmap status, the day's report with the numbers from
the runs.

Carry-overs, not part of this todo unless cheap: commit pins for the `crossplane-build` and
`tfprovider-build` stages and checksums for the fetched Kubernetes, etcd and Terraform binaries; the
service still deploys from an uploaded tree, not from the GitHub repository (`railway service source
connect`); a live `etcdutl snapshot restore` with the service stopped has not been done; the
serving-certificate SAN comparison looked order-sensitive on 2026-11-25 (hypothesis); the harness's
`functions-spike` SKIP branch for an authorization error is not known to have been exercised; an
empty untracked file literally named `*.txt` sits in the repo root; the earlier handoff's mention of
`XRailwayProject` (since renamed `XSpike`) is historical.
