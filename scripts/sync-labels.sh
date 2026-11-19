#!/usr/bin/env bash
set -euo pipefail

# Syncs all 11 AgenticSE labels to the current GitHub repository using `gh`.
# Usage: ./scripts/sync-labels.sh [owner/repo]

REPO_FLAG=()
if [[ $# -ge 1 && -n "$1" ]]; then
  REPO_FLAG=(--repo "$1")
fi

sync_label() {
  local name="$1"
  local color="$2"
  local desc="$3"
  gh label create "$name" --color "$color" --description "$desc" --force "${REPO_FLAG[@]}"
}

sync_label "epic"              "7057ff" "High-level feature decomposed by the Architect Agent (targets epic/<id>)"
sync_label "bug"               "d73a4a" "Fast-track bug fix or small refinement (targets main directly)"
sync_label "blocked"           "cfd3d7" "Waiting on one or more dependency PRs to merge"
sync_label "ready"             "0e8a16" "Unblocked and eligible for the next agent to pick up"
sync_label "in-progress"       "1d76db" "Claimed and actively being implemented"
sync_label "review"            "5319e7" "PR open and awaiting Architect review (or Human + Vision review for Epics)"
sync_label "question"          "fbca04" "Specification unclear; awaiting clarification comment"
sync_label "changes-requested" "d93f0b" "PR requires fixes from CI failure or Architect review"
sync_label "needs-human"       "b60205" "Retry cap exceeded or escalated; automation paused until human intervenes"
sync_label "kick-off"          "006b75" "Ephemeral trigger label placed on 1 issue to wake an idle Implementer"
sync_label "halt"              "e99695" "Ephemeral control label to cancel an active Implementer run on drastic PR rework"

echo "Synced all 11 AgenticSE labels."
