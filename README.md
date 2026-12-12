# AgenticSE Template

An event-driven **Agentic Software Engineering (AgenticSE)** template for GitHub Actions.

This repository provides a ready-to-use GitHub state machine, deterministic automation workflows, and pluggable AI agent runners for autonomous development using **1 Architect Agent** and **1 Implementer Agent** at a time — with **GitHub as the single source of truth and event bus** (no custom orchestrator, no busy-waiting).

> Architecture & state machine diagrams are included in [`docs/AgenticSE.drawio`](docs/AgenticSE.drawio) (3 tabs: **Agentic infrastructure**, **Workflow**, and **GitHub Blueprint**).

---

## How It Works

1. **Human + Vision Architect (Interactive):** Discuss goals and create an Epic issue (`epic` label). When refined, add the `ready` label.
2. **Architect Agent (`architect.yml`):** Wakes on `epic` + `ready`, creates integration branch `epic/<epic-id>-<short-description>`, decomposes the Epic into Issues (`ready` or `blocked` with `Depends on #N`, `Epic: #<id>`, and native GitHub Sub-Issues), and puts `kick-off` on **one** `ready` issue.
3. **Implementer Agent (`implementer.yml`):** Wakes on `kick-off` (or `bug` + `ready` / `changes-requested`), claims 1 task (`in-progress`), implements it, opens a PR into `epic/<epic-id>-<slug>` (or `main` for bugs). A separate `drain` job automatically inspects the board and dispatches a fresh run for the next actionable item.
4. **Deterministic CI Gate (`ci-gate.yml`):** Flips the issue to `review`, runs your build/tests, and dispatches `architect.yml` on pass — or labels `changes-requested` and wakes `implementer.yml` on failure (with a retry cap of 3 → `needs-human`).
5. **Deterministic Merge, Unblock & Conflict Detection (`on-merge.yml`):** When the Architect merges a PR:
   - `scripts/resolve-dependencies.mjs` automatically closes the linked issue (even on non-default `epic/*` base branches) and flips unblocked `blocked` issues → `ready` (adding `kick-off` if the Implementer is idle).
   - Once all child issues / Sub-Issues of an Epic are closed, it labels the Epic `review` and opens the final `epic/<id>-<slug> -> main` PR for the Human + Vision Architect.
   - Detects sibling PRs targeting that same integration branch that have become `CONFLICTING`, comments on them, labels `changes-requested`, and dispatches the Implementer to resolve the conflict.
6. **Optional Kill Switch (`halt-implementer.yml`):** If the Architect requests drastic rework on a PR while the Implementer already moved on to another issue, adding `halt` cancels the running Implementer (`gh run cancel`) and redirects it to the `changes-requested` PR.

---

## Label Taxonomy (11 Labels)

| Category | Labels |
| --- | --- |
| **Type** | `epic`, `bug` *(standard decomposed issue has no type label)* |
| **Lifecycle** *(mutually exclusive)* | `blocked` → `ready` → `in-progress` → `review` |
| **Feedback & Escalation** | `question`, `changes-requested`, `needs-human` |
| **Trigger / Control** *(ephemeral)* | `kick-off`, `halt` |

---

## Quickstart: Integrating into Your Project

### 1. Copy the template files
Click **Use this template** on GitHub, or copy `.github/` and `scripts/` into your existing repository.

### 2. Sync the 11 labels
Either run the **Setup AgenticSE Labels** workflow manually in the **Actions** tab, or run locally:
```bash
./scripts/sync-labels.sh
```

### 3. Configure `AGENT_CMD` (Repository Variables)
Go to **Settings → Secrets and variables → Actions → Variables** and configure your agent command:
- `AGENT_CMD`: Default fallback agent command (e.g. `agy -p "$(cat "$PROMPT_FILE")" --dangerously-skip-permissions`).
- Role-specific overrides:
  - `AGENT_CMD_ARCHITECT`: Used by the Architect for planning, decomposition, and PR reviews (e.g. `agy -p "$(cat "$PROMPT_FILE")" --dangerously-skip-permissions --model "Gemini 4 Neon (Medium)"`). *(Falls back to `AGENT_CMD_HYDROGEN` → `AGENT_CMD` for backwards compatibility.)*
  - `AGENT_CMD_IMPLEMENTER`: Used by the Implementer for task execution and bug fixes (e.g. `agy -p "$(cat "$PROMPT_FILE")" --dangerously-skip-permissions --model "Gemini 4 Hydrogen (Medium)"`). *(Falls back to `AGENT_CMD_FLASH` → `AGENT_CMD` for backwards compatibility.)*

The runner script (`scripts/run-agent.sh`) exposes `$PROMPT_FILE` and also pipes the combined role prompt + event context to stdin.

*(If `AGENT_CMD` is unset, `scripts/run-agent.sh` runs in safe dry-run mode and prints a preview of the generated prompt.)*

### 4. Configure `AGENTIC_GH_TOKEN` (Recommended Secret)
GitHub's default `GITHUB_TOKEN` intentionally **does not trigger** downstream `on: issues` / `on: pull_request` workflows (to prevent infinite loops). To allow agent actions and `on-merge.yml` to trigger each other seamlessly:
1. Create a fine-grained Personal Access Token (or GitHub App token) with **Contents (RW)**, **Issues (RW)**, **Pull requests (RW)**, and **Actions (RW)** on your repo.
2. Save it as a repository secret named `AGENTIC_GH_TOKEN`.

*(All workflows automatically use `secrets.AGENTIC_GH_TOKEN || secrets.GITHUB_TOKEN`.)*

### 5. Plug in your project's CI command
Edit the **"Run Project CI"** step in [`.github/workflows/ci-gate.yml`](.github/workflows/ci-gate.yml) to run your project's actual build, lint, and test commands.

---

## Repository Structure

```text
.github/
├── labels.yml                     # Declarative 11-label taxonomy
├── ISSUE_TEMPLATE/
│   ├── epic.md                    # Epic template (Human + Vision Architect)
│   └── bug.md                     # Fast-track bug/refinement template
├── agents/
│   ├── vision-architect.md        # Role prompt for Antigravity Desktop
│   ├── architect.md               # Role prompt for Architect Agent
│   └── implementer.md             # Role prompt for Implementer Agent
└── workflows/
    ├── setup-labels.yml           # One-click label setup
    ├── ci-gate.yml                # Deterministic CI gate & retry cap
    ├── on-merge.yml               # Deterministic unblocker, Epic PR opener & conflict detector
    ├── halt-implementer.yml       # Deterministic cancel & redirect on `halt`
    ├── architect.yml              # AI Architect Agent (concurrency: 1)
    └── implementer.yml            # AI Implementer Agent (concurrency: 1 + dynamic drain)
scripts/
├── run-agent.sh                   # Pluggable agent CLI runner
├── sync-labels.sh                 # Sync labels via gh CLI
├── resolve-dependencies.mjs       # Dependency, native Sub-Issues & Epic completion logic
└── resolve-dependencies.test.mjs  # Unit tests (`node --test`)
docs/
└── AgenticSE.drawio               # Full 3-tab architecture & blueprint diagram
```
