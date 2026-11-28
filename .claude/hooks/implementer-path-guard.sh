#!/usr/bin/env bash
# PreToolUse guard scoped to the implementer agent (.claude/agents/implementer.md, hooks:):
# refuse Edit and Write on pipeline configuration and on .git. The agent's prose already says
# these are the central thread's; this makes it hold. Exit 2 blocks the call and returns the
# message to the agent. Nothing else is inspected, and the hook never changes a file.
set -euo pipefail
input="$(cat)"
path="$(printf '%s' "${input}" | python3 -I -c 'import json,sys
d=json.load(sys.stdin); print(d.get("tool_input",{}).get("file_path",""))' 2>/dev/null || true)"
[ -n "${path}" ] || exit 0
rel="${path#"${PWD}/"}"
case "${rel}" in
  .git|.git/*|*/.git|*/.git/*|.claude|.claude/*|.github|.github/*|CLAUDE.md|*/CLAUDE.md)
    echo "implementer: ${rel} is pipeline configuration or git metadata;" \
         "the central thread edits it, report the need instead" >&2
    exit 2 ;;
esac
exit 0
