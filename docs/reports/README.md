# Development reports

One report per working session that ships something. Each report says what landed on `main`, how it
was verified, what was decided, and what was left open, so the project's history reads from here
rather than from Slack threads or git archaeology.

Reports complement, not replace, the other pages: [Roadmap and status](../roadmap.md) is the
current truth and gets edited in place; a report is a dated record whose existing text is not
rewritten afterwards except to fix errors. Each phase of the [roadmap](../roadmap.md) also gets a
**phase review**, written when the phase closes: what it set out to do, what it delivered, how it
was verified, how the reviews changed the design, and what remains. The phase reviews live here
beside the dated reports; each dated report says at its top which phase review it belongs to, and
each phase review lists its reports.

## Conventions

- File name `YYYY-MM-DD.md`, one per day worked; a second session on the same day appends a new
  dated section. A report may cover the preceding days when they had no report of their own.
- Sections, in order: **Summary**, **Shipped** (PRs with merge commits), **Verified** (what was
  actually run and the result), **Decided**, **Found** (problems discovered, fixed or not),
  **Open** (what the next session should pick up).
- Facts only: numbers come from a run, not from memory; anything not run is listed as not verified.
- Add the new report to `SUMMARY.md` under this section, newest first, and to the table below with
  the phase it belongs to; write the phase line under the report's title.
- A PR that carries the report itself cannot know its own merge commit; write "this PR" in the
  Merge column and let the next session fill in the SHA.

## Phase reviews

| Review | Covers | Reports |
|--------|--------|---------|
| [Phase 2 review](phase-2-review.md) | B1 to B5 and etcd client authentication (PRs #5 to #10); the deploy that closed the phase (PRs #13 to #15) is recorded in the 2026-11-25 report | [2026-11-21](2026-11-21.md) (B1), [2026-11-22](2026-11-22.md), [2026-11-24](2026-11-24.md), [2026-11-25](2026-11-25.md) |
| [Phase 1 review](phase-1-review.md) | the control-plane image proven natively (2026-08), merged 2026-11-21 (PR #3) | [2026-11-21](2026-11-21.md) |

## Reports

| Date | Phase | Summary |
|------|-------|---------|
| [2026-12-05](2026-12-05.md) | 3 | PR #26 (Phase 3 item 4, endpoint publishing through a `RailwayPublishTarget` allowlist) merged on 2026-12-04 as `507cf02`; a docs-only session: the new GitBook section [Platform APIs](../platform/overview.md) with user pages for `KubernetesCluster`, `Workload` and publishing an endpoint to Railway (examples, field tables, verdicts, revoking, a comparison with Terraform state), and the merged state of PR #26 on the roadmap and the architecture pages; nothing run on the harness or live in that session; session 2: the first live proof on DigitalOcean from the Railway-hosted plane (`main` `5d26702`): a `KubernetesCluster` Ready in about 7 minutes, the `helm` preset (ingress-nginx) and the `hermes` preset answering over HTTPS through the Ingress, then deletion; two Composition bugs found and fixed on the branch `fix/live-proof-findings` (`version: latest` sent to the upgrade endpoint on every reconcile, the hermes container crash-looping under `drop: [ALL]`), the token scopes in the runbook corrected, and usage findings (sizing, a trailing newline in the Secret, late Secret updates, deletion order); publishing to Railway still harness-proven only; session 3: PR #28 with the two fixes merged as `9153a8d` and `main` deployed to Railway (deployment `b90be3d3`), the image-loaded Compositions read back with both fixes, nothing created from them; the admin links page decided as the next feature; session 4: a duplicate test on the harness (two Workloads sharing a `targetNamespace` are both accepted and deleting one removes the namespace under the other; a second publisher of one variable is held at `Synced=False` while its `Published` condition still reads `True`; not fixed) and a fourth `Workload` preset, `openclaw`, in PR #30 (open, not merged) on the branch `phase-3/openclaw-preset`, rendered on the harness in that session; its review (five lenses, all approve with notes) and a fix round that requires TLS with `host` and fixes `host` at creation; session 5: the `openclaw` preset proven live on a DOKS cluster (`sfo3`) from the branch's build, without a model call: `Ready=True` in 126 seconds, the endpoint and the Control UI page over HTTPS through ingress-nginx, a WebSocket upgrade, a restart with the state kept, then deletion; three fixes from the run (a `home` subdirectory for the state, `trustedProxies` required with `host`, no empty image), the finding that a 2 GB node is too small, and a safe teardown order; PR #30 still open, not merged |
| [2026-12-04](2026-12-04.md) | 3 | Phase 3 item 4, the fix round of PR #26 after CHANGES REQUESTED: the [Terraform concepts review](../architecture/terraform-concepts.md) and its three harness spikes (the allowlist read through function-go-templating's `ExtraResources`, one writer per variable, freeze on revoke), seven decisions, and the new publish design: an operator-owned cluster-scoped `RailwayPublishTarget` named by `targetRef`, the URL computed from the spec and gated on the Ingress Object, the Secret and `Variable` named `railway-publish-<target>-<variable>-<hash>`, the verdict in `status.publish` and a `Published` condition; the re-review of the fix delta (APPROVE WITH NOTES from all five lenses) and its notes applied; harness-proven only (`verify` 187 PASS, 0 FAIL, 2 SKIP), nothing run against the Railway API, live proof pending; next: off-volume snapshot copies, then a rendered diff in CI |
| [2026-12-02](2026-12-02.md) | 3 | Phase 3 item 4: the `Workload`'s optional `spec.publish.railway` writes the endpoint to a pre-existing Railway service as a `Variable` (a composed Secret and Variable, CEL-gated to the hermes preset with TLS so the value is always an `https` URL); harness-proven, with the real Railway API refusing the fake token and nothing written (`verify` 147 PASS, 0 FAIL, 3 SKIP); two first-run findings fixed (a stale expected variable name in the check, the token check failing closed on a vanished pid); the `/ship` pipeline gained a fix round; the live write-back is pending with the DOKS proof |
| [2026-11-29](2026-11-29.md) | 3 | Phase 3 item 3: the `Workload` XRD (`hermes`, `helm` and `manifests` presets) and its one Composition `workload-presets`, the two per-cluster `ProviderConfig`s composed by `KubernetesCluster`, the PVC-protection controller added to the plane; proven on the harness against the plane itself through a harness-only `ProviderConfig/local` (`verify` 138 PASS, 0 FAIL, 3 SKIP); two findings fixed on the way (CEL typed-schema check on the XRD, the PVC finalizer); the live DOKS proof still pending |
| [2026-11-28](2026-11-28.md) | 3 | Shipping day for the functions spike: PRs #19 (`/code-todo`) and #20 (Phase 3 item 1) reviewed by the lens panel, fixed and merged; the `implementer` agent's shell restored with a Bash allowlist (#21); `main` deployed to Railway (48536ea7) with the review fixes; session 2: Phase 3 item 2, the provider check (provider-digitalocean archived, provider-upjet-digitalocean v1.0.2 chosen, Go 1.27 needed), the decisions, then the build: provider-upjet-digitalocean, provider-kubernetes and provider-helm as supervised processes, `DIGITALOCEAN_TOKEN` on the B4 path, the `KubernetesCluster` XRD and DOKS Composition, all proven on the harness with a fake token (`verify` 113 PASS, 0 FAIL, 2 SKIP), reviewed by the five lenses and fixed in the same PR (#24; one provider-written kubeconfig Secret, the conversion assertion, compositions last and non-fatal); the live cluster waits for the token |
| [2026-11-26](2026-11-26.md) | 3 | Planning: Phase 3's workload layer becomes a `Workload` XRD with presets and Phase 3 is rewritten as an ordered plan; session 2: composition functions as supervised processes, proven on the harness and on Railway after a first deploy that crash-looped on port 8080, then the review fixes; Phase 3 item 1 done |
| [2026-11-25](2026-11-25.md) | [2](phase-2-review.md) | First deploy to Railway: the Phase 1 project reused, two deploy-day fixes (Dockerfile validator, token character set), the control plane up and the `Project` smoke test passed over the internet; Phase 2 done |
| [2026-11-24](2026-11-24.md) | [2](phase-2-review.md) | Preparing the first Railway deploy: the supervisor configures its public endpoint from Railway's own variables; the deploy and template runbook |
| [2026-11-22](2026-11-22.md) | [2](phase-2-review.md) | Phase 2 B2: start as root to own the volume, then drop privileges via `su-exec`; session 2: B3, secrets at rest, audit, 90-day exported credentials; session 3: B4, the Railway token out of every component's environment; session 4: B5, etcd quota, snapshots on the volume, GOMEMLIMIT per process; session 5: etcd client authentication, the last Phase 1 finding; session 6: the Phase 2 review page |
| [2026-11-21](2026-11-21.md) | [1](phase-1-review.md), [2](phase-2-review.md) | Toolchain restored, GitBook docs live, `/ship` pipeline in use, Phase 1 control plane merged and reviewed; session 2: Phase 2 B1, one persistent state root |
