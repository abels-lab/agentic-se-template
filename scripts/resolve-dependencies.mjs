#!/usr/bin/env node
/**
 * Deterministic dependency & Epic completion resolver for AgenticSE.
 *
 * Parses issue bodies for:
 *   - Dependencies: `Depends on #12`, `Depends on #12, #13`, `Blocked by #12`
 *   - Parent Epic:  `Epic: #5` or `Parent Epic: #5`
 *
 * Pure helper functions are exported for unit testing.
 * When executed directly (`node scripts/resolve-dependencies.mjs`), it uses
 * `gh` CLI to:
 *   1. Inspect all open `blocked` issues and flip any whose dependencies are
 *      all closed from `blocked` -> `ready`.
 *   2. If at least one issue became `ready` and no `implementer.yml` run is
 *      currently queued/in_progress, add `kick-off` to the first unblocked issue.
 *   3. If a parent Epic is referenced by the merged issue, check whether all
 *      child issues of that Epic are closed. If so, label the Epic `review` and
 *      open the `epic/<id> -> main` PR (if not already open).
 */

import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";

/**
 * Extract unique issue numbers from dependency lines like:
 *   Depends on #12
 *   Depends on #12, #13
 *   Blocked by: #7 and #8
 */
export function parseDependencies(body = "") {
  const deps = new Set();
  const lineRegex = /^\s*(?:[-*]\s*)?(?:depends\s+on|blocked\s+by)\s*:?\s*(.+)$/gim;
  let match;
  while ((match = lineRegex.exec(body)) !== null) {
    const refs = match[1].matchAll(/#(\d+)/g);
    for (const ref of refs) {
      deps.add(Number(ref[1]));
    }
  }
  return [...deps].sort((a, b) => a - b);
}

/**
 * Extract the parent Epic issue number from lines like:
 *   Epic: #5
 *   Parent Epic: #5
 */
export function parseParentEpic(body = "") {
  const match = body.match(/^\s*(?:[-*]\s*)?(?:parent\s+)?epic\s*:?\s*#(\d+)/im);
  return match ? Number(match[1]) : null;
}

/**
 * Extract linked issue number from a PR body (e.g. `Closes #12`, `Fixes #12`).
 */
export function parseClosingIssue(prBody = "") {
  const match = prBody.match(/(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#(\d+)/i);
  return match ? Number(match[1]) : null;
}

/**
 * Given a list of blocked issues `{ number, body }` and a Set of closed issue
 * numbers, return the issue numbers that are now completely unblocked.
 */
export function findUnblockedIssues(blockedIssues, closedIssueNumbers) {
  const unblocked = [];
  for (const issue of blockedIssues) {
    const deps = parseDependencies(issue.body);
    if (deps.length > 0 && deps.every((dep) => closedIssueNumbers.has(dep))) {
      unblocked.push(issue.number);
    }
  }
  return unblocked;
}

function gh(args, parseJson = false) {
  const out = execFileSync("gh", args, { encoding: "utf8" }).trim();
  if (!parseJson) return out;
  return out ? JSON.parse(out) : null;
}

function isImplementerBusy() {
  const runs =
    gh(
      [
        "run",
        "list",
        "--workflow=implementer.yml",
        "--limit=5",
        "--json=status",
      ],
      true
    ) || [];
  return runs.some((r) => r.status === "in_progress" || r.status === "queued");
}

function runCli() {
  const mergedIssueArg = process.env.MERGED_ISSUE_NUMBER || "";
  const prBody = process.env.PR_BODY || "";
  const mergedIssueNumber = mergedIssueArg
    ? Number(mergedIssueArg)
    : parseClosingIssue(prBody);

  console.log(`Merged issue number: ${mergedIssueNumber ?? "none detected"}`);

  // 1. Fetch all closed issues & open blocked issues
  const allIssues =
    gh(
      [
        "issue",
        "list",
        "--state=all",
        "--limit=500",
        "--json=number,title,state,body,labels",
      ],
      true
    ) || [];

  const closedSet = new Set(
    allIssues.filter((i) => i.state === "CLOSED").map((i) => i.number)
  );
  if (mergedIssueNumber) {
    closedSet.add(mergedIssueNumber);
  }

  const blockedIssues = allIssues.filter(
    (i) =>
      i.state === "OPEN" &&
      (i.labels || []).some((l) => l.name === "blocked")
  );

  const unblocked = findUnblockedIssues(blockedIssues, closedSet);
  console.log(`Newly unblocked issues: ${JSON.stringify(unblocked)}`);

  for (const num of unblocked) {
    gh(["issue", "edit", String(num), "--remove-label=blocked", "--add-label=ready"]);
    gh([
      "issue",
      "comment",
      String(num),
      "--body",
      "All dependencies are now merged. Automatically moved from `blocked` to `ready`.",
    ]);
  }

  if (unblocked.length > 0 && !isImplementerBusy()) {
    const first = unblocked[0];
    console.log(`Implementer is idle; applying kick-off to #${first}`);
    gh(["issue", "edit", String(first), "--add-label=kick-off"]);
  }

  // 2. Check if the merged issue belongs to a parent Epic and whether all child issues are closed
  if (!mergedIssueNumber) return;

  const mergedIssue = allIssues.find((i) => i.number === mergedIssueNumber);
  const epicNumber = parseParentEpic(mergedIssue?.body || "");
  if (!epicNumber) {
    console.log("No parent Epic referenced on merged issue.");
    return;
  }

  const epicChildren = allIssues.filter(
    (i) => i.number !== epicNumber && parseParentEpic(i.body || "") === epicNumber
  );
  const openChildren = epicChildren.filter(
    (i) => i.state === "OPEN" && i.number !== mergedIssueNumber
  );

  console.log(
    `Parent Epic #${epicNumber}: ${epicChildren.length} child issue(s), ${openChildren.length} still open.`
  );

  if (epicChildren.length > 0 && openChildren.length === 0) {
    console.log(`All child issues for Epic #${epicNumber} are closed! Marking Epic for review.`);
    gh([
      "issue",
      "edit",
      String(epicNumber),
      "--remove-label=ready",
      "--remove-label=in-progress",
      "--add-label=review",
    ]);

    const epicBranch = `epic/${epicNumber}`;
    const existingPrs =
      gh(
        [
          "pr",
          "list",
          "--head",
          epicBranch,
          "--base=main",
          "--state=open",
          "--json=number,url",
        ],
        true
      ) || [];

    let prUrl = existingPrs[0]?.url;
    if (!prUrl) {
      const epicIssue = allIssues.find((i) => i.number === epicNumber);
      const title = epicIssue?.title || `Epic #${epicNumber}`;
      prUrl = gh([
        "pr",
        "create",
        "--base=main",
        "--head",
        epicBranch,
        "--title",
        `${title} (Epic #${epicNumber})`,
        "--body",
        `All child issues for #${epicNumber} have been implemented and merged into \`${epicBranch}\`.\n\nCloses #${epicNumber}\n\nReady for Human + Vision Architect review.`,
      ]);
    }

    gh([
      "issue",
      "comment",
      String(epicNumber),
      "--body",
      `All ${epicChildren.length} child issues are closed. Epic moved to \`review\` — final PR into \`main\`: ${prUrl}`,
    ]);
  }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  runCli();
}
