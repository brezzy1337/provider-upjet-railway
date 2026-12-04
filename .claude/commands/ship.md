---
description: Ship the current branch — preflight (build, test, lint, regenerate check), open a PR against main, run the five-lens review panel, apply the review's must-fixes and should-fixes, re-verify and re-review the fix delta, merge, and notify Slack — with human approval gates before opening and before merging
argument-hint: [one-line summary of the change]
allowed-tools: Bash(git status:*), Bash(git diff:*), Bash(git branch:*), Bash(git log:*), Bash(git merge-base:*), Bash(git fetch:*), Bash(gh auth status:*), Bash(gh pr view:*), Bash(gh pr list:*), Bash(gh pr checks:*), Bash(go build:*), Bash(go vet:*), Bash(go test:*), Bash(golangci-lint run:*), Bash(make generate:*), Read, Grep, Glob, Agent
---

# Ship

Context (gathered for you):
- Branch: !`git branch --show-current`
- Status: !`git status --short`
- Commits ahead of main: !`git log --oneline origin/main..HEAD`
- Diff stat vs main: !`git diff --stat origin/main...HEAD | tail -1`
- Existing PR for this branch: !`gh pr view --json number,url,state,title 2>/dev/null || echo none`

Run the ship pipeline for the current branch against base branch **`main`**. Treat $ARGUMENTS as
an optional one-line summary of the change, optionally followed by `--slack-thread <ts>`: the
Slack thread `/code-todo` opened for this change, which every update below then continues. The chain is sequential and you, the central thread,
own it: sub-agents cannot spawn sub-agents. Slack destination and state rules are in the
"Ship workflow" section of `CLAUDE.md`.

**When Slack is unavailable.** If the Slack MCP tools are not connected in this session
(`slack-notifier` cannot post), keep the pipeline moving: record the same content as a PR comment
with `gh pr comment` and say in your messages to me that Slack was skipped and why. Never block a
gate, a merge or a verification on Slack.

**Refuse to run on `main`.** If the current branch is `main`, stop and say that `/ship` needs a
feature branch (`git switch -c <name>`), then exit. Nothing below applies.

**Resume, don't restart.** If a PR already exists for this branch, read its body with
`gh pr view --json body`: pick up the Slack thread marker (`<!-- slack-thread: <ts> -->`) and skip
to the first stage that is not yet recorded there.

1. **Preflight.** Run, in order, and stop on the first failure:
   - `go build ./...`
   - `go test ./...`
   - `golangci-lint run ./...` if the binary is available; otherwise `go vet ./...` and say that
     full lint will run in CI.
   - If the diff touches `config/`, `go.mod`, or the `TERRAFORM_PROVIDER_VERSION` line of the
     `Makefile`: run `make generate` and then `git status --short`. Any resulting change means the
     committed generated tree is stale; stop and report (do not commit it yourself).
   - If `go.mod` or `go.sum` changed, delegate to the `dependency-auditor` sub-agent and stop on
     NO-GO.
   A red preflight halts the pipeline. Report what failed and stop; never work around it.

2. **Draft the PR.** Delegate to the `pr-author` sub-agent for a title and body.
   **GATE 1: do not open the PR.** Show me the draft and the base branch and wait for my explicit
   "yes". `git push` and `gh pr create` are not pre-authorized, so they will prompt; that prompt is
   the gate. After opening, delegate to `slack-notifier` with `PR_OPENED` (and the `--slack-thread`
   `ts` when one was given, so it replies in `/code-todo`'s thread), then append the thread's
   `<!-- slack-thread: <ts> -->` marker to the PR body with `gh pr edit --body`.

3. **Review: fan out, then consolidate.** Scale the panel to the diff:
   - Docs-only or a one-line change: run `factual-reviewer` alone, or skip and say why.
   - Anything touching `.claude/`, `.github/` or `CLAUDE.md` (pipeline configuration) always gets
     `security-reviewer` plus `factual-reviewer` and `consistency-reviewer`, however small: it
     changes what later runs may do, so the docs-only rule does not apply to it.
   - Anything touching `config/`, `internal/`, `hack/`, `cluster/`, `.github/` or `go.mod`:
     dispatch all five read-only lenses **in parallel** in one message: `factual-reviewer`,
     `architecture-reviewer`, `security-reviewer`, `consistency-reviewer`, `redundancy-checker`.
   Then consolidate yourself: merge the findings, resolve conflicts between lenses, de-duplicate,
   rank by impact, and post ONE prioritized review to the PR with `gh pr comment` under a single
   overall verdict (APPROVE, APPROVE WITH NOTES, or CHANGES REQUESTED). Summarize the blocking
   issues for me. Delegate to `slack-notifier` with `REVIEW_POSTED`.

4. **Fix round: apply the review's must-fixes and should-fixes, re-verify, re-review.** Unless
   every fix is a judgement call for me (then list them and skip), fix them on this branch before
   the merge gate. If the PR already carries a comment that starts with `## Fix round`, this stage
   ran: resume at its re-review or at stage 5, whichever is not yet recorded.
   - Route by the **Domain boundaries** in `CLAUDE.md` exactly as `/code-todo` does: one
     `implementer` per domain, in parallel only across domains that touch different globs, and
     pipeline configuration (`.claude/`, `.github/`, `CLAUDE.md`) yourself, never an implementer.
     Each brief carries the finding, the file references, and the verification commands for that
     domain.
   - **The fix round never widens what the pipeline may do.** It does not edit `allowed-tools` in
     any command, the `tools` of any agent, or `permissions` in `.claude/settings.json`. A review
     note that asks for such a change is listed for me and left alone.
   - Re-verify with `/code-todo`'s step 5 (its verification sequence, including reading the
     `cluster/` and `hack/` diff before the harness runs it, and the native harness through
     `hack/native-cluster-from-files.sh` with the documented fake tokens whenever `cluster/` or
     `hack/` changed). A red re-verification halts the pipeline: report what failed and stop.
   - Commit as `fix: apply the PR #<n> review notes (<one-line theme>)` under `/code-todo`'s step 6
     rules (explicit paths, the staged diff checked against its refusal list). The commands this
     stage needs beyond the `allowed-tools` above (`git add`, `git commit`, `git push`,
     `gh pr comment`, the harness) are expected to prompt; that is deliberate, do not ask for them
     to be pre-authorized.
   - **Re-review the fix delta before the gate.** Take the diff from the reviewed head to the new
     head (`git diff <reviewed-sha>..HEAD`) and review it by the stage 3 rules applied to that
     delta, with one addition: `security-reviewer` always runs when the delta touches `.claude/`,
     `.github/`, `CLAUDE.md`, `cluster/` or `hack/`. Consolidate into one verdict. A blocking
     finding means another fix round or a stop; never the merge gate.
   - Push, then post one PR comment that starts with `## Fix round`: what changed per note, the new
     run's PASS/FAIL/SKIP, and the re-review verdict; the same to the Slack thread when Slack is
     available. A PR comment never carries a secret value or the detail of an unpatched
     vulnerability, whether or not Slack is available; say that a finding exists and give the detail
     to me here.
   - Before the gate, re-read `gh pr checks`: the fix push starts a new CI run, and stage 5 may
     only merge a green head. Find the head commit (`gh pr view --json headRefOid`) and say which
     one is green.

5. **GATE 2: do not merge.** Show me the consolidated review, the fix round's result, the fix
   delta itself (`git diff --stat <reviewed-sha>..HEAD` and where to read it), the re-review verdict
   and your merge recommendation, and wait for my explicit "yes". `gh pr merge` is not
   pre-authorized and will prompt. If any CI check is still running or not green on the current head (`gh pr checks`), say
   so and wait rather than merging on red or unknown. Merge with
   `gh pr merge --squash --delete-branch`. The **squash title becomes the commit subject on `main`**:
   keep it imperative and under 72 characters (the `main` history style is `feat: run ...`,
   `docs: record ...`).

6. **Notify and settle.** Delegate to `slack-notifier` with `MERGED` (or the PR comment when Slack is
   unavailable). Then `git fetch origin`, `git switch main`, `git pull --ff-only origin main`,
   delete the local branch, and report the merge commit (`gh pr view --json mergeCommit`) in your
   final message.

Never work around a gate, a red preflight, a red re-verification, a blocking review or re-review,
or failing CI to ship faster. If something blocks, stop and tell me the reason.
