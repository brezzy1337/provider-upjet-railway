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
#   - a few flags of the listed commands that write a file or run another program: `--output`
#     on git, `-o`/`-exec`/`-toolexec`/`-vettool` on go, and the output, upload, request-body
#     and config flags of curl.
# This also extends the implementer path guard (implementer-path-guard.sh, Edit and Write) to
# the shell: with redirections and in-place editors refused, an agent has no Bash route to
# write a file directly.
#
# This is a scope, not a sandbox. `go test`, `make generate` and the harness run repository
# code, including code an implementer has just edited. The boundary behind this hook is the
# central thread's read of the diff and the human gates on push, PR and merge.
#
# Exit 2 blocks the call and returns the message to the agent; exit 0 lets it through. Fail
# closed: a missing or malformed agent name, a missing agent file, a `tools:` line without Bash
# patterns, unparsable input, a missing command or a missing python3 all block.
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
    sys.exit(0)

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
def words(s):
    return s.split()
matched = any(argv == words(x) for x in exact) or any(argv[:len(words(p))] == words(p) and len(argv) >= len(words(p)) for p in prefixes)
if not matched:
    refuse("%r is not on the command list of this agent; report the need to the central thread instead of working around it. %s" % (cmd, allowed))

# Flags of the listed commands that write a file or run another program.
rest = argv[1:]
def flag(names):
    for a in rest:
        for n in names:
            if a == n or a.startswith(n + "="):
                return a
    return None
hit = None
if argv[0] == "git":
    hit = flag(["--output"])
elif argv[0] == "go":
    hit = flag(["-o", "--o", "-exec", "--exec", "-toolexec", "--toolexec", "-vettool", "--vettool"])
elif argv[0] == "curl":
    hit = flag(["--output", "--remote-name", "--remote-name-all", "--output-dir", "--config", "--upload-file",
                "--data", "--data-raw", "--data-binary", "--data-urlencode", "--data-ascii", "--json", "--form",
                "--form-string", "--dump-header", "--cookie-jar", "--trace", "--trace-ascii", "--stderr",
                "--netrc-file", "--libcurl", "--etag-save", "--hsts", "--alt-svc"])
    if hit is None:
        for a in rest:
            if re.fullmatch(r"-[A-Za-z0-9#:]+", a) and re.search(r"[oOKTdFDcJ]", a):
                hit = a
                break
            if re.match(r"(?i)(file|ftp|scp|sftp|smb|telnet|dict|gopher|ldap|tftp)s?:", a):
                hit = a
                break
if hit is not None:
    refuse("%s is refused on %s: it writes a file, sends one or runs another program. %s" % (hit, argv[0], allowed))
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
