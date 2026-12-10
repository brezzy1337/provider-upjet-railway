# CLAUDE.md — provider-upjet-railway

Crossplane provider for Railway, generated with **Upjet v2** from
`terraform-community-providers/railway`. Bun/Theurgy conventions do not apply here; this is a Go
(1.26) / Crossplane / Terraform-plugin project using the standard Upjet layout
(`config/` hand-written config, `apis/` + `internal/controller/` + `package/crds/` generated).

Start with `docs/README.md` (GitBook-synced documentation: concepts, roadmap, architecture) and then
`.claude/handoff/railway-control-plane-handoff.md`, the 2026-08 record of what was verified and the
lessons learned building the control plane. When status changes, update `docs/roadmap.md`; when a
session ships something, add or extend the day's report under `docs/reports/` (conventions in its README).

Commands: `make generate` (regenerate after touching `config/`), `go build ./...`, `go test ./...`,
`hack/dev-cluster.sh` (kind + Crossplane + CRDs), `hack/run-provider.sh` (provider out-of-cluster).
Never commit tokens; `RAILWAY_TOKEN` must be a workspace/account token. Generated files
(`zz_*.go`, `package/crds/*.yaml`, `examples-generated/`) are committed but never hand-edited.

## Ship workflow

Changes land through `/ship`, not by pushing to `main`. The command runs a sequential pipeline
on the current feature branch: preflight -> open PR -> review -> fix round (with a re-review of the
fix delta) -> merge -> notify and settle. The central thread owns the chain (sub-agents cannot
spawn sub-agents); it runs each stage and passes output to the next.

Stages and ownership:
- **Preflight**: `go build ./...`, `go test ./...`, `golangci-lint run ./...` (or `go vet` when the
  linter is absent), and `make generate` + clean `git status` whenever `config/`, `go.mod` or the
  Terraform provider version changed. If `go.mod`/`go.sum` changed, `dependency-auditor` must return
  GO. If `.claude/` changed, the central thread also runs
  `bash .claude/hooks/test-agent-bash-guard.sh` by hand (it is not a step of the `/ship` command
  yet; CI runs it on every pull request and on pushes to `main` and `release-*`). A red preflight
  stops the pipeline.
- **Open PR**: `pr-author` drafts the title and body; **opening requires human approval** (`git
  push` and `gh pr create` are not pre-authorized, so they prompt; `.claude/settings.json` also
  lists them under `permissions.ask` so the gate holds in auto mode).
- **Review**: fan out to the read-only panel in parallel, scaled to the diff:
  `factual-reviewer`, `architecture-reviewer`, `security-reviewer`, `consistency-reviewer`,
  `redundancy-checker`. The central thread then consolidates the reports into one prioritized
  review with a single verdict and posts it to the PR. Docs-only changes get `factual-reviewer`
  alone; pipeline configuration (`.claude/`, `.github/`, `CLAUDE.md`) always gets
  `security-reviewer`, `factual-reviewer` and `consistency-reviewer`, however small.
- **Fix round**: the central thread applies the review's must-fixes and should-fixes on the
  branch (routed by the Domain boundaries, pipeline configuration edited by the central thread
  only), re-runs the preflight and, when `cluster/` or `hack/` changed, the native harness; a red
  re-verification stops the pipeline. It commits `fix: apply the PR #<n> review notes (...)`, re-reviews the fix
  delta by the Review rules (`security-reviewer` always when the delta touches `.claude/`,
  `.github/`, `CLAUDE.md`, `cluster/` or `hack/`), pushes, and posts a summary to the PR. The fix
  round never edits `allowed-tools`, agent `tools` or `permissions`.
- **Merge**: **merging requires human approval** (`gh pr merge` is not pre-authorized). Squash
  merge with an imperative title under 72 characters (it becomes the commit subject), delete the
  branch, never merge on red or unfinished CI.
- **Notify**: `slack-notifier` posts each transition to one thread in Slack channel
  **`#railway-upjet-provider`** via the Slack MCP. Change the channel here and nowhere else. After
  the merge the central thread settles: fast-forwards local `main`, deletes the local branch and
  reports the merge commit.

Keep the review lenses distinct: one dimension each, no overlapping roles. Each reviewer returns
findings in the same shape (severity, file, issue, fix, verdict) so consolidation is mechanical.
Reviewers never comment on generated `zz_*` files except to flag a hand edit; they review the
`config/` cause instead.

State lives outside the session: the PR body holds the change summary, the consolidated review and
a trailing `<!-- slack-thread: <ts> -->` marker; the Slack thread holds running status. When the
Slack MCP is unavailable in a session, the same updates go in as PR comments and the pipeline does
not block on Slack. If the pipeline is interrupted, re-run `/ship`: it reads the PR and the marker
and resumes rather than starting over.

Gates are not optional. Never work around a red preflight, a red re-verification, a blocking
review or re-review, failing CI, or a merge gate to ship faster; surface it to a human with the
reason.

## Sub-Agent Orchestration

The main session is the orchestrator: it routes work to sub-agents and assembles the results, and
the result is only as good as the routing and the brief. Sub-agents cannot spawn sub-agents, so
every chain is driven from the main session.

### Routing: parallel, sequential, or background

Default to the safest pattern that fits; when unsure, go sequential (a wrong parallel split
conflicts on files, a wrong sequence only costs time). **Parallel** only when the slices sit in
different domains below, none needs another's output, and no two touch the same file.
**Sequential** when one slice consumes another's output, slices share a file, or the scope has to
be understood first. **Background** for research and analysis that edits nothing (reading upstream
source, confirming a tag or flag, auditing a dependency).

### Domain boundaries (parallel splits)

A parallel split is safe only across these; two slices in one domain are sequential.

- **Upjet config**: `config/**`, `extensions/**`, `package/crossplane.yaml`. Its outputs
  (`apis/**/zz_*.go`, generated controllers under `internal/controller/**`, `package/crds/*.yaml`,
  `examples-generated/**`) are regenerated with `make generate`, never edited, and belong to this
  domain.
- **Provider runtime**: `cmd/**`, `internal/clients/**`, `internal/features/**`,
  `internal/version/**`, `examples/**`.
- **Build and dependencies**: `Makefile`, `go.mod`, `go.sum`, `build/**`, `scripts/**` (pins,
  modules, the shared makelib).
- **Images**: `cluster/images/**` (the control-plane Dockerfile, the `control-plane.sh` supervisor,
  the image Makefile, and the provider image) and `cluster/compositions/**` (the plane's own product
  XRDs and Compositions, copied into the image and applied by the supervisor at boot).
- **Harness and scripts**: `hack/**` (the native harness, `dev-cluster.sh`, `run-provider.sh`, the
  upstream patch).
- **Docs**: `docs/**` (including `docs/SUMMARY.md`), `README.md`.
- **Pipeline config**: `.claude/**`, `.github/**`, `CLAUDE.md`. Edited by the central thread only,
  never by an implementer, and always reviewed by `security-reviewer` in `/ship`.

### Dependency chains (sequential order)

- `config/` -> `make generate` -> provider runtime that uses the new types.
- Supervisor (`control-plane.sh`) -> harness check that proves it (`hack/native-cluster.sh
  verify`) -> docs that describe it. Version pins are declared in the Dockerfile `ARG`s and the
  `Makefile` (the harness reads most of them from the Makefile and repeats only the Kubernetes and
  etcd pins literally), so a pin bump is one sequential slice across the Images, Build and Harness
  domains.
- Upstream Terraform provider version -> patch rebase (`hack/upstream/`) -> regenerate.
- Research (upstream source, Crossplane behaviour) -> implement -> harness -> docs.

### Invocation protocol (every dispatch)

A sub-agent starts with a fresh context and cannot ask follow-ups; a thin brief is the usual cause
of a bad result. Every dispatch carries: **context** (what is going on, which constraints must
survive, for this repo at least: generated files are never hand-edited, secrets never go on a
command line, pins move together), **instructions** (the change, narrowly), **file references**
(exact paths), **success criteria** (the commands that prove it and the expected result).

Weak: "add the function to the supervisor". Strong (illustrative; the names are from the Phase 3
functions spike): "In `cluster/images/control-plane/control-plane.sh` add `start_functions` after
`start_crossplane`, starting `${CONTROL_PLANE_BIN_DIR}/function-go-templating` with `--address
127.0.0.1:${CONTROL_PLANE_FUNCTION_PORT_BASE}` and `--tls-certs-dir`; done when `bash -n` passes and
`hack/native-cluster.sh verify` reports the new `function-go-templating ... mTLS` check PASS".

### Guardrails

- A single-domain change is one implementer, not three; group small related edits.
- Four independent read-only analyses run in parallel, not one by one.
- Reviewers never comment on generated `zz_*` files except to flag a hand edit.
- An agent's Bash scope is enforced by a hook, not by its `tools:` line alone: every agent that
  lists `Bash(...)` patterns wires `.claude/hooks/agent-bash-guard.sh <agent-name> || exit 2` as
  a `PreToolUse` hook on `Bash` in its frontmatter. The hook reads the patterns from that same
  `tools:` line (kept on one line) and refuses any other command, chaining, pipes, redirections,
  interpreters, and every option that is not on its short per-command list. It is a scope, not a
  sandbox: `go test`, `make generate` and the harness still run repository code.
  `bash .claude/hooks/test-agent-bash-guard.sh` proves the behaviour and the wiring of every
  agent file; CI runs it (the `agent-guard` job) and the central thread runs it by hand whenever
  `.claude/` changed. A command or option an agent turns out to need is added by the central
  thread after a human says so, never worked around.
- `.claude/settings.json` denies `git push --force`, `git push -f` and `gh repo delete` for every
  session, the central thread included, as a backstop: nothing in this workflow uses them. The
  rules match the start of a command, so they back up the ask rule on `git push`, not replace it.
- `CLAUDE_CODE_SUBAGENT_MODEL` may route focused slices to a lighter model; a per-agent `model`
  field overrides it.

### Dependency safety

Go modules (`go.mod`, `go.sum`), and the pinned upstream artifacts (Kubernetes, etcd, Crossplane,
Terraform, the Terraform provider, composition functions) are the supply chain. Before adding or
bumping any of them: confirm the module or tag exists at its canonical source, prefer a release at
least 7 days old unless it is a security fix, and run `dependency-auditor` (GO or NO-GO) for any
`go.mod` change (with `govulncheck` when available). Pins are exact tags, never floating; the
binaries the Dockerfile and the harness download (Kubernetes, etcd, Terraform) are not yet
checksum-verified, an open item. Never weaken module verification (`GOFLAGS=-mod=mod`,
`GONOSUMDB`, `GOFLAGS=-insecure`). Renovate (`.github/renovate.json5`) opens the bump PRs; it has
no release-age cooldown configured yet, so the 7-day rule is applied by hand at review until one
is added. Escalate rather than bypass: a sub-7-day version or a disabled check is a decision for a
human, stated with the reason.

## Feature implementation (/code-todo)

`/code-todo` is the implement-and-review front half; `/ship` is the PR half. It reads a change
request, routes it by the Domain boundaries above, dispatches `implementer` sub-agents with the
full four-part brief, verifies the whole (build, test, lint, `make generate` when `config/`
changed, the native harness when `cluster/` or `hack/` changed, run through
`hack/native-cluster-from-files.sh` so no secret is on a command line), commits to a feature branch
(`<type>/<slug>` with type `docs`, `fix`, `chore` or `phase-N`, as in `phase-3/functions-spike`),
posts the diff summary to Slack through `slack-notifier` (`DIFF_READY`, same channel as `/ship`),
and **waits for an explicit "yes" in the terminal**. Slack is where the diff is read; approval
comes back in the session; the run does not poll Slack. On the yes it hands the branch to `/ship`
with `--slack-thread <ts>`, so `/ship` opens the PR (its own gate), runs the review panel, gates the
merge and notifies, all in that same thread.

Boundaries that keep the halves clean: `/code-todo` has no `git push`, `gh pr create` or `gh pr
merge` in its tools; only the central thread commits, staging explicit paths and checking the staged
diff for secrets first; implementers edit and verify inside their globs, cannot push, commit, stash
or call `gh` (their Bash calls are checked by the hook described under Guardrails), and report a
cross-domain need instead of reaching across; pipeline configuration is never an implementer's
slice; a new or bumped dependency goes through `dependency-auditor` first. State lives on the branch
and in the Slack thread (its `ts` travels to `/ship` on the command line and then into the PR body),
so an interrupted run resumes from the branch.
