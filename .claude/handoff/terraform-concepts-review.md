# Handoff: Terraform concepts and how they map to this project

_Written 2026-12-03, at the end of the session that built Phase 3 items 2 to 4. Paste the prompt
below into a fresh session. Everything here is stated as of branch `phase-3/endpoint-publish` at
`c3717bc` (PR #26, open, review verdict CHANGES REQUESTED); verify before relying on it._

## The prompt

Run a technical review of Terraform's core concepts and how each one maps (or fails to map) to
provider-upjet-railway, then use it to settle the design of the publish allowlist. This is a
research and design session: read, verify on the harness where a claim can be tested, write the
review up, and bring decisions to the user. Do not build the allowlist until the user has chosen a
design.

### Why this review exists

PR #26 adds `spec.publish.railway` to the `Workload` XRD: the Composition writes the Hermes endpoint
to a pre-existing Railway service as a `Variable`. The five-lens review returned CHANGES REQUESTED.
The central finding is a confused deputy: the plane writes with one account-wide `RAILWAY_TOKEN`, so
whoever can create a Workload can write a variable on any service that token covers. The user chose
to fix this with an operator-owned allowlist ("option 2") and observed that the problem resembles
what Terraform already solves. The user also asked a question this review must answer plainly:
**"we are using Terraform schemas in our project, so how does that play into this?"**

### What to establish first: how this repo uses Terraform (verify each point in the code)

The short version to confirm or correct: Terraform is this provider's execution engine and schema
source, but not its source of truth.

- **Schema.** `config/schema.json` is the Terraform provider schema of
  `terraform-community-providers/railway` (9 resources: project, environment, service, variable,
  variable_collection, shared_variable, custom_domain, service_domain, tcp_proxy). Upjet reads it
  through `config/provider.go` and generates the CRDs (`package/crds/`), Go types (`apis/`) and
  controllers (`internal/controller/`) with `make generate`. A Terraform attribute becomes a CRD
  field: `required` becomes a CEL "required parameter" rule, `computed` lands in
  `status.atProvider`, `sensitive` becomes a `...SecretRef` (inputs) or a connection-secret key
  (outputs). That last rule is why `railway_variable.value` appears as `valueSecretRef` and why
  PR #26 had to compose a Secret.
- **Execution.** The provider runs the real Terraform CLI (1.5.7) against a native provider binary
  from an offline filesystem mirror (`internal/clients/`, `TerraformSetupBuilder`; supervisor:
  `start_provider` in `cluster/images/control-plane/control-plane.sh`; the Railway binary is built
  from source with `hack/upstream/0001-remove-resource-on-not-found.patch`).
  provider-upjet-digitalocean works the same way with `terraform-provider-digitalocean`.
- **State.** Find out exactly where Terraform state lives per managed resource in Upjet's CLI mode
  (a per-resource workspace directory under the provider's `TMPDIR`), what is in it, how it is
  rebuilt from the Kubernetes object (`crossplane.io/external-name` plus `status.atProvider`), and
  what that means: etcd is the source of truth, the tfstate is a cache. Read the Upjet v2 source in
  the Go module cache (`pkg/terraform`, `pkg/controller`, `pkg/resource`), not memory.
- **Identity.** `config/external_name.go` sets `IdentifierFromProvider` for every resource: the
  Terraform ID is the Crossplane external name.
- **Lifecycle.** Map `terraform plan/apply/refresh/destroy/import` to Upjet's Observe, Create,
  Update and Delete, and `lifecycle` blocks (`prevent_destroy`, `ignore_changes`) to
  `managementPolicies` and `initProvider`. The not-found patch exists because of how Observe uses
  refresh.

### The concept map to produce

For each Terraform concept, say what it is, what the equivalent is here, where it lives in this
repo, and any gap. At least: provider schema; provider configuration and credentials
(`provider` blocks, aliases) versus `ProviderConfig`/`ClusterProviderConfig`; state and locking;
resource identity and import (adopting an existing remote object); plan versus apply; drift
detection; `lifecycle` rules; variable `validation` blocks versus XRD CEL rules; sensitive values;
modules versus Compositions and XRDs; workspaces versus namespaces; provider-level guards such as
the AWS provider's `allowed_account_ids`/`forbidden_account_ids`; policy as code (Sentinel, OPA);
`moved`/`removed` blocks versus CRD versioning; dependency ordering (the graph) versus
`dependsOn`, references and readiness.

### The questions the map must answer for PR #26

1. **Ownership and takeover.** Terraform refuses to create a resource that already exists unless it
   is imported. Railway's API upserts variables. What does the Railway Terraform provider do on
   Create when a variable of that name already exists on the service, and what does Upjet then do?
   Read the upstream provider source (clone at the pinned tag; the harness keeps one under
   `.work/native/src/terraform-provider-railway`). If the plane silently adopts and later deletes a
   hand-made variable, propose the guard.
2. **Scope guard.** Is there a Terraform-provider-level or Upjet-level place to enforce an allowlist
   (as `allowed_account_ids` does), or must it live in the Composition? Compare: CEL on the XRD,
   the Composition reading an operator-owned object, a namespaced `ProviderConfig` per tenant.
3. **Reading the allowlist.** `function-go-templating` v0.13.3 documents an `ExtraResources`
   feature (its README section "ExtraResources", `extraresources.go`, `example/extra-resources`;
   clone at `.work/native/src/function-go-templating`). Prove on the native harness that a
   Composition on this plane can read a cluster-scoped object through it. This is unverified and
   the proposed design depends on it. Note the earlier claim that an allowlist needs
   `function-extra-resources` as a fourth supervised function was wrong; correct it in
   `docs/reports/2026-12-02.md` (Decided) when the fix round runs.
4. **The design under consideration.** An operator-owned, cluster-scoped target object (working
   name `RailwayPublishTarget`: service ID, environment ID, permitted variable names or prefix,
   optionally the namespaces allowed to reference it) and `spec.publish.railway.targetRef` on the
   Workload instead of raw IDs, modelled on StorageClass/IngressClass. Open points the user has not
   decided: namespace binding; refuse or allow takeover of a variable the plane did not create;
   whether this ships in PR #26 or as a follow-up with publish disabled meanwhile.

### Deliverable

A review page under `docs/` (suggest `docs/architecture/terraform-concepts.md`, added to
`docs/SUMMARY.md`), written for a reader who knows Kubernetes but not Upjet: the concept map as a
table, the answers to the four questions with file references, what was verified on the harness and
what was only read, and a recommendation for the allowlist design with the decisions left to the
user. Bring the decisions to the user before any implementation.

### State of the work (do not lose this)

- **PR #26** (`phase-3/endpoint-publish`, head `c3717bc`): open, consolidated review posted as a PR
  comment, verdict CHANGES REQUESTED. Slack thread `1796233989.383709` in #railway-upjet-provider;
  the marker is in the PR body. The fix round has NOT started. CI had not started on the PR when
  this was written (no workflow runs for the branch, unlike #24 and #25); check `gh pr checks 26`.
- **Must-fix list** (full text in the PR comment): a DNS-1123 pattern on `spec.hermes.host`; derive
  the published URL from the spec in the same pass and gate on the composed Ingress Object being
  Ready, not on `status.endpoint`; the publish scope (the allowlist, plus name rules: `variableName`
  ending in `_ENDPOINT` or `_URL`, reserved names refused); a less collidable endpoint Secret name;
  a re-review rule for the `/ship` fix round (the fix delta is re-reviewed, `security-reviewer`
  always when it touches `.claude/`, `.github/`, `CLAUDE.md`, `cluster/` or `hack/`; the fix round
  never edits permissions or `allowed-tools`); doc contradictions (the Secret is `<name>-endpoint`,
  the variable is `<METADATA_NAME>_ENDPOINT`; the XRD `variableName` description; the architecture
  page's Workload section; CLAUDE.md's one-line pipeline summary and Notify bullet; the uncommitted
  "offline render test" claim).
- **User decisions already made:** publish scope is option 2 (allowlist) with the name rules as
  defence in depth; `/ship` permissions stay unchanged (no `allowed-tools` or `settings.json`
  change; say in `ship.md` that the fix round's commands are expected to prompt).
- **Harness:** `hack/native-cluster-from-files.sh <key> <railway-token> <do-token> up|verify` with
  the fake tokens (`.work/native/secrets/`, gitignored); last result on this branch 147 PASS,
  0 FAIL, 3 SKIP. `hack/native-cluster.sh clean` before booting on another session's state.
- **Process:** `/code-todo` then `/ship` (the repo's `.claude/commands/ship.md`, which now has a fix
  round; a plugin skill also named `ship` exists and is not the repo pipeline). Pipeline
  configuration is edited by the central thread only. This file is uncommitted; commit it with the
  fix round or drop it once the review page exists.
- **Still pending from earlier items:** the live DOKS proof of items 2 to 4 (needs the sealed
  `DIGITALOCEAN_TOKEN` and `RAILWAY_DEPLOYMENT_DRAINING_SECONDS=100` in the Railway dashboard, then
  a deploy of `main`); the OIDC gateway in front of Hermes.
