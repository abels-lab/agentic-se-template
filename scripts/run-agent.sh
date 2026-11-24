#!/usr/bin/env bash
set -euo pipefail

# Pluggable Agent Runner for AgenticSE
#
# Combines a role prompt (.github/agents/<role>.md) with the runtime event context
# and invokes your configured autonomous agent CLI (Agy, Claude Code, Codex, Gemini CLI, etc.).
#
# Required args:
#   $1 - role name: "architect" | "implementer"
#   $2 - path to a text/markdown file containing the task/event context
#
# Configuration via repository Variables / Secrets:
#   AGENT_CMD - Command template to execute. The combined prompt file path is
#               exposed as $PROMPT_FILE and also passed via stdin.
#               Example:
#                 AGENT_CMD='agy run --non-interactive --prompt-file "$PROMPT_FILE"'
#                 AGENT_CMD='claude -p "$(cat "$PROMPT_FILE")" --dangerously-skip-permissions'

ROLE="${1:?Usage: run-agent.sh <architect|implementer> <context-file>}"
CONTEXT_FILE="${2:?Usage: run-agent.sh <architect|implementer> <context-file>}"
PROMPT_TEMPLATE=".github/agents/${ROLE}.md"

if [[ ! -f "$PROMPT_TEMPLATE" ]]; then
  echo "Error: Role prompt file not found: $PROMPT_TEMPLATE" >&2
  exit 1
fi

if [[ ! -f "$CONTEXT_FILE" ]]; then
  echo "Error: Context file not found: $CONTEXT_FILE" >&2
  exit 1
fi

PROMPT_FILE="$(mktemp "/tmp/agentic-${ROLE}-XXXXXX.md")"
trap 'rm -f "$PROMPT_FILE"' EXIT

{
  cat "$PROMPT_TEMPLATE"
  printf '\n\n---\n\n# Current Event & Board Context\n\n'
  cat "$CONTEXT_FILE"
} > "$PROMPT_FILE"

export ROLE
export PROMPT_FILE
export GH_PROMPT_DISABLED=1
export GH_NO_UPDATE_NOTIFIER=1
export NO_COLOR=1
export CI=true

if [[ -z "${AGENT_CMD:-}" ]]; then
  echo "::warning::AGENT_CMD is not configured. Running in dry-run mode (set repo variable AGENT_CMD to invoke your Agy/agent CLI)."
  echo "=== Dry-Run Prompt Preview ($ROLE) ==="
  head -n 60 "$PROMPT_FILE"
  exit 0
fi

echo "Invoking ${ROLE} agent via AGENT_CMD..."
bash -c "$AGENT_CMD" < "$PROMPT_FILE"
