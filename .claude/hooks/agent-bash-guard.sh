#!/usr/bin/env bash
# PreToolUse guard for the Bash tool of a sub-agent. Wired in the agent's frontmatter as
#   bash "${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/agent-bash-guard.sh" <agent-name>
# with matcher "Bash", so it runs only while that sub-agent runs; the central thread is not
# affected.
#
# Why it exists. The `Bash(...)` entries in an agent's `tools:` line state which commands the
# agent is meant to run, and this hook is what enforces them: each Bash call is checked against
# the patterns in the agent's own `tools:` line, which stays the single source of the list.
# `Bash(go build:*)` allows `go build` and `go build <arguments>`; `Bash(make generate)` allows
# exactly that command.
#
# What is refused, whatever the list says:
#   - anything that is not one plain command: `;` `&` `|` `<` `>` `$` backticks, backslashes,
#     parentheses, braces and line breaks, quoted or not. That removes chaining, pipes,
#     redirections, substitutions, background jobs and `VAR=x command` prefixes (those do not
#     match a pattern either).
#   - interpreters and in-place editors (python, perl, node, ruby, `sh -c`, `sed -i`, ...): they
#     match no pattern. The only `bash` accepted is an exact `bash -n <file>` entry.
#   - any option that is not on the short per-command list in FLAGS below. Options are allowed
#     by name, not refused by name, because the listed commands have many options that write a
#     file or start another program (`--output` on git, `-o`, `-exec`, `-coverprofile` on go,
#     `--fix` on golangci-lint, `-o` and `-d` on curl) and an abbreviation or a new option would
#     slip past a deny list. A listed command without an entry in FLAGS takes no options at all.
#   - `go mod` other than graph, why, verify and download; `osv-scanner` other than a source
#     scan of paths (no `fix`, `update`, `image`); any curl argument that is not one
#     `https://` URL; an option value that starts with `-`.
#   - a word that could expand, through a glob, into an option (it starts with `-`, `*`, `?` or
#     `[` and holds a glob character).
# This extends the intent of the implementer path guard (implementer-path-guard.sh, Edit and
# Write) to the shell: redirections, in-place editors and the file-writing options of the
# listed commands are refused. It does not make a write impossible; see the next paragraph.
#
# This is a scope, not a sandbox. `go test`, `make generate` and the harness run repository
# code, including code an implementer has just edited, and `go build` of one main package
# leaves a binary in the working directory. The boundary behind this hook is the central
# thread's read of the diff and the human gates on push, PR and merge.
#
# Exit 2 blocks the call and returns the message to the agent; exit 0 lets it through. Inside
# this script every failure is a refusal: a missing or malformed agent name, a missing agent
# file, no `tools:` line or more than one, a `tools:` line without Bash patterns (keep `tools:`
# on one line), unparsable input, a tool other than Bash, a missing command, a missing python3.
# A hook that cannot start at all (this file missing or unreadable) exits 127, which the hook
# runner does not treat as a refusal; the frontmatter wiring therefore ends in `|| exit 2`, and
# test-agent-bash-guard.sh asserts that wiring for every agent.
set -uo pipefail
root="${CLAUDE_PROJECT_DIR:-${PWD}}"
agent="${1:-}"
command -v python3 >/dev/null 2>&1 || { echo "agent bash guard: python3 is missing, refusing the command" >&2; exit 2; }
# The tool input arrives on stdin; read it first, since the Python below is passed with -c.
input="$(cat)"
script='import json, os, re, shlex, sys

def refuse(msg):
    print("agent bash guard: " + msg, file=sys.stderr)
    sys.exit(2)

# Any failure to understand the input or the allowlist is a refusal (exit 2), never a Python
# traceback (exit 1, which the hook runner treats as a non-blocking error and lets the call
# through).
try:
    root, agent = sys.argv[1], sys.argv[2]
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", agent):
        refuse("no valid agent name was passed to the hook, refusing the command")
    d = json.load(sys.stdin)
    if not isinstance(d, dict):
        raise ValueError("tool input is not an object")
    tool = d.get("tool_name", "")
    ti = d.get("tool_input") or {}
    if not isinstance(ti, dict):
        raise ValueError("tool_input is not an object")
    cmd = ti.get("command", "")
    if not isinstance(cmd, str):
        raise ValueError("command is not a string")
except SystemExit:
    raise
except Exception as e:
    refuse("could not parse the tool input (%s), refusing the command" % e)

if tool != "Bash":
    refuse("this hook only judges Bash calls and got %r, refusing" % tool)

# The allowlist is the Bash(...) patterns of the tools: line in the agent file frontmatter.
exact, prefixes = set(), []
try:
    with open(os.path.join(root, ".claude", "agents", agent + ".md"), encoding="utf-8") as f:
        lines = f.read().split("\n")
    if not lines or lines[0].strip() != "---":
        raise ValueError("the agent file has no frontmatter")
    tools_line = None
    for line in lines[1:]:
        if line.strip() == "---":
            break
        if line.startswith("tools:"):
            if tools_line is not None:
                raise ValueError("the agent file has more than one tools: line")
            tools_line = line
    if tools_line is None:
        raise ValueError("the agent file has no tools: line")
    for pat in re.findall(r"Bash\(([^)]*)\)", tools_line):
        pat = pat.strip()
        if pat.endswith(":*"):
            prefixes.append(pat[:-2].strip())
        elif pat.endswith(" *"):
            prefixes.append(pat[:-2].strip())
        elif pat and "*" not in pat:
            exact.add(pat)
        else:
            raise ValueError("unsupported Bash pattern %r" % pat)
    if not exact and not any(prefixes):
        raise ValueError("the tools: line lists no Bash command")
    if not all(prefixes):
        raise ValueError("an empty Bash prefix would allow everything")
except SystemExit:
    raise
except Exception as e:
    refuse("could not read the command list of agent %s (%s), refusing the command" % (agent, e))

allowed = "allowed for %s: %s" % (agent, ", ".join(sorted(exact) + sorted(p + " ..." for p in prefixes)))
cmd = cmd.strip()
if not cmd:
    refuse("Bash call without a command, refusing")
bad = sorted(set(re.findall(r"[;&|<>$`\\(){}\n\r]", cmd)))
if bad:
    shown = " ".join("newline" if c in "\n\r" else c for c in bad)
    refuse("only one plain command is accepted, without %s (no chaining, pipes, redirections, substitutions or background jobs). Use Edit/Write for file changes and report anything else you need. %s" % (shown, allowed))
try:
    argv = shlex.split(cmd)
except ValueError as e:
    refuse("could not split the command (%s), refusing" % e)
if not argv:
    refuse("Bash call without a command, refusing")
# Match on the words, so spacing does not matter and a quoted word cannot pose as two.
exact_words = [x.split() for x in exact]
prefix_words = [p.split() for p in prefixes]
if any(argv == x for x in exact_words):
    sys.exit(0)
if not any(argv[:len(p)] == p for p in prefix_words):
    refuse("%r is not on the command list of this agent; report the need to the central thread instead of working around it. %s" % (cmd, allowed))

# Options are allowed by name. Key: the leading words of the command. Value: the option names
# (an option may be written name=value) and patterns for the forms that carry a number.
FLAGS = {
    ("git", "diff"): ({"--", "--stat", "--name-only", "--name-status", "--numstat", "--shortstat", "--summary",
                       "--cached", "--staged", "--patch", "-p", "--unified", "--no-color", "--no-ext-diff",
                       "--no-renames", "-M", "-w", "-b", "--check", "--diff-filter", "--word-diff"}, [r"-U\d+"]),
    ("git", "log"): ({"--", "--oneline", "-n", "--max-count", "--stat", "--patch", "-p", "--name-only",
                      "--name-status", "--format", "--pretty", "--since", "--until", "--author", "--grep", "-i",
                      "--graph", "--decorate", "--no-merges", "--merges", "--first-parent", "--follow", "--all",
                      "--reverse", "--date", "--abbrev-commit", "-S", "-G", "--no-color", "--no-ext-diff"},
                     [r"-\d+", r"-U\d+"]),
    ("git", "status"): ({"--", "--short", "-s", "--porcelain", "--branch", "-b", "--untracked-files", "-uno",
                         "-uall", "-unormal", "--ignored"}, []),
    ("go", "build"): ({"-v", "-race", "-tags", "-trimpath"}, []),
    ("go", "test"): ({"-run", "-skip", "-count", "-v", "-race", "-short", "-tags", "-timeout", "-json",
                      "-failfast", "-cover", "-parallel", "-p", "-shuffle", "-list", "-vet"}, []),
    ("go", "vet"): ({"-v", "-tags", "-json"}, []),
    ("go", "list"): ({"-m", "-json", "-versions", "-u", "-deps", "-test", "-tags", "-retracted", "-find", "-e"}, []),
    ("go", "mod"): ({"-m", "-vendor", "-json"}, []),
    ("go", "version"): ({"-m", "-v"}, []),
    ("golangci-lint", "run"): ({"--timeout", "-v", "--verbose", "--new-from-rev", "--build-tags", "--tests",
                                "--allow-parallel-runners", "--concurrency", "-j", "--enable", "-E", "--disable",
                                "-D", "--enable-only", "--default", "--show-stats", "--max-issues-per-linter",
                                "--max-same-issues", "--color"}, []),
    ("govulncheck",): ({"-json", "-show", "-mode", "-test", "-tags", "-scan", "-format", "-version"}, []),
    ("osv-scanner",): ({"--lockfile", "-L", "--recursive", "-r", "--format", "--json", "--no-ignore", "--offline",
                        "--verbosity", "--call-analysis", "--no-call-analysis", "--version"}, []),
    ("curl",): ({"--silent", "--show-error", "--fail", "--location", "--head", "--include", "--compressed",
                 "--header", "-H", "--max-time", "-m", "--connect-timeout", "--retry"}, [r"-[sSfLIi]+"]),
}
spec = None
for n in (2, 1):
    if tuple(argv[:n]) in FLAGS:
        spec, rest = FLAGS[tuple(argv[:n])], argv[n:]
        break
if spec is None:
    refuse("%r is on the command list but this hook has no option list for it, refusing; the central thread adds one to FLAGS" % " ".join(argv[:2]))
names, patterns = spec
is_go = argv[0] in ("go", "govulncheck")
for a in rest:
    if a[:1] in "-*?[" and re.search(r"[*?\[\]]", a):
        refuse("%r could expand into an option, refusing. %s" % (a, allowed))
    if not a.startswith("-") or a == "-":
        continue
    name = a.split("=", 1)[0]
    if is_go and name.startswith("--"):
        name = name[1:]
    # A value that itself starts with "-" could be handed on as an option by the command
    # (golangci-lint passes --new-from-rev to git), so it is refused.
    if "=" in a and a.split("=", 1)[1].startswith("-"):
        refuse("the value of %s starts with -, refusing" % a)
    if name in names or any(re.fullmatch(p, a) for p in patterns):
        continue
    refuse("option %s is not on the short list this hook accepts for %r (options that write a file, send one or run another program are left out on purpose); report the need to the central thread. Accepted: %s" % (a, " ".join(argv[:2] if len(argv) > 1 and tuple(argv[:2]) in FLAGS else argv[:1]), " ".join(sorted(names)) or "none"))

# Subcommands and arguments that change files or leave the network scope.
if argv[:2] == ["go", "mod"]:
    sub = argv[2] if len(argv) > 2 else ""
    if sub not in ("graph", "why", "verify", "download"):
        refuse("go mod %s is refused: only graph, why, verify and download are accepted (the others rewrite go.mod, go.sum or vendor/)" % (sub or "without a subcommand"))
if argv[0] == "osv-scanner":
    # Only scanning source: `osv-scanner [scan [source]] [options] <paths>`. Anything else
    # that is not a path (fix, update, image, a future subcommand) is refused.
    pos, skip = [], False
    for a in rest:
        if skip:
            skip = False
        elif a in ("--lockfile", "-L", "--format", "--verbosity"):
            skip = True
        elif not a.startswith("-"):
            pos.append(a)
    if pos[:1] == ["scan"]:
        pos = pos[1:]
        if pos[:1] == ["source"]:
            pos = pos[1:]
    for a in pos:
        if not (a.startswith((".", "/")) or "/" in a or "." in a):
            refuse("osv-scanner %s is refused: only scan and scan source of paths are accepted" % a)
if argv[0] == "curl":
    urls, i = 0, 0
    takes_value = {"--header", "-H", "--max-time", "-m", "--connect-timeout", "--retry"}
    while i < len(rest):
        a = rest[i]
        if a.startswith("-"):
            if a in takes_value:
                i += 1
                if i >= len(rest) or (a in ("--header", "-H") and rest[i].startswith("@")):
                    refuse("curl %s needs a literal value, refusing" % a)
            elif a.split("=", 1)[0] in ("--header",) and a.split("=", 1)[-1].startswith("@"):
                refuse("curl --header from a file is refused")
        elif re.match(r"https://[A-Za-z0-9]", a):
            urls += 1
        else:
            refuse("curl argument %r is refused: only options from the list and one https:// URL are accepted" % a)
        i += 1
    if urls != 1:
        refuse("curl takes exactly one https:// URL here, got %d" % urls)
sys.exit(0)
'
printf '%s' "${input}" | python3 -I -c "${script}" "${root}" "${agent}"
rc=$?
# Anything but a clean allow or a clean refusal (a crash, a signal) is a refusal.
if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 2 ]; then
  echo "agent bash guard: the check itself failed (exit ${rc}), refusing the command" >&2
  exit 2
fi
exit "${rc}"
