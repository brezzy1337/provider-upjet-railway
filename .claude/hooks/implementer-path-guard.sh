#!/usr/bin/env bash
# PreToolUse guard scoped to the implementer agent (.claude/agents/implementer.md, hooks:):
# refuse Edit and Write on pipeline configuration, on .git, and on anything outside the
# repository. The agent's prose already says these are the central thread's; this makes it
# hold. Exit 2 blocks the call and returns the message to the agent; exit 0 lets it through.
# Fail closed: unparsable input, a missing path on an Edit/Write, or a missing python3 all
# block, because this hook is the only enforcement of the rule. Paths are canonicalised
# (symlinks and ".." resolved) against the project root before matching, so "./.claude/x" and
# "docs/../CLAUDE.md" are refused like their plain forms.
set -uo pipefail
root="${CLAUDE_PROJECT_DIR:-${PWD}}"
command -v python3 >/dev/null 2>&1 || { echo "implementer path guard: python3 is missing, refusing the edit" >&2; exit 2; }
# The tool input arrives on stdin; read it first, since the Python below is passed with -c.
input="$(cat)"
script='import json, os, sys
root = os.path.realpath(sys.argv[1])
try:
    d = json.load(sys.stdin)
except Exception:
    print("implementer path guard: could not parse the tool input, refusing the edit", file=sys.stderr); sys.exit(2)
tool = d.get("tool_name", "")
path = (d.get("tool_input") or {}).get("file_path", "")
if tool not in ("Edit", "Write"):
    sys.exit(0)
if not path:
    print("implementer path guard: %s without a file_path, refusing" % tool, file=sys.stderr); sys.exit(2)
full = os.path.realpath(path if os.path.isabs(path) else os.path.join(root, path))
# Resolve the parent too, so a not-yet-existing file under a symlinked directory is judged by
# where it would really land.
rel = os.path.relpath(full, root)
if rel.startswith(".."):
    print("implementer path guard: %s resolves outside the repository (%s), refusing" % (path, full), file=sys.stderr); sys.exit(2)
parts = rel.lower().split(os.sep)
protected = {".git", ".claude", ".github"}
if parts[0] in protected or ".git" in parts or rel.lower() == "claude.md" or parts[-1] == "claude.md":
    print("implementer path guard: %s is pipeline configuration or git metadata; the central thread edits it, report the need instead" % rel, file=sys.stderr); sys.exit(2)
sys.exit(0)
'
printf '%s' "${input}" | python3 -I -c "${script}" "${root}"
