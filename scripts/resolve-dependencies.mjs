#!/usr/bin/env node
/**
 * Deterministic dependency & Epic completion resolver for AgenticSE.
 *
 * Parses issue bodies for:
 *   - Dependencies: `Depends on #12`, `Depends on #12, #13`, `Blocked by #12`
 *   - Parent Epic:  `Epic: #5`, `Parent Epic: #5`, or `Part of #5`
 *
 * Pure helper functions are exported for unit testing.
 * When executed directly (`node scripts/resolve-dependencies.mjs`), it uses
 * `gh` CLI to:
 *   1. Close the merged PR's linked issue if it is still `OPEN` (e.g. when
 *      merged into a non-default `epic/*` integration branch).
 *   2. Inspect all open `blocked` issues and flip any whose dependencies are
 *      all closed from `blocked` -> `ready`.
 *   3. If at least one issue became `ready` and no `implementer.yml` run is
 *      currently queued/in_progress, add `kick-off` to the first unblocked issue.
 *   4. If a parent Epic is referenced by the merged issue, check whether all
 *      child issues of that Epic are closed. If so, label the Epic `review` and
 *      open the `epic/<id>* -> main` PR (if not already open).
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
 *   Part of #5
 */
export function parseParentEpic(body = "") {
  const match = body.match(/^\s*(?:[-*]\s*)?(?:(?:parent\s+)?epic|part\s+of)\s*:?\s*#(\d+)/im);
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

/**
 * Parse `git ls-remote --heads origin "epic/<id>*"` output and return the
 * matching Epic branch name (`epic/<id>` or `epic/<id>-<slug>`), falling back
 * to `epic/<id>`.
 */
export function parseEpicBranchFromLsRemote(output = "", epicNumber) {
  const exact = `epic/${epicNumber}`;
  const prefix = `epic/${epicNumber}-`;
  for (const line of output.split(/\r?\n/)) {
    const match = line.match(/refs\/heads\/(.+)$/);
    if (!match) continue;
    const branch = match[1].trim();
    if (branch === exact || branch.startsWith(prefix)) {
      return branch;
    }
  }
  return exact;
}

function findEpicBranch(epicNumber) {
  try {
    const out = execFileSync(
      "git",
      ["ls-remote", "--heads", "origin", `epic/${epicNumber}*`],
      { encoding: "utf8" }
    ).trim();
    return parseEpicBranchFromLsRemote(out, epicNumber);
  } catch {
    return `epic/${epicNumber}`;
  }
}

function gh(args, parseJson = false) {
  const out = execFileSync("gh", args, { encoding: "utf8" }).trim();
  if (!parseJson) return out;
  return out ? JSON.parse(out) : null;
}

/**
 * Select the lowest-numbered unblocked issue and format its dispatch target label.
 */
export function selectNextUnblocked(unblocked = [], allIssues = []) {
  if (!unblocked.length) return null;
  const sorted = [...unblocked].sort((a, b) => a - b);
  const number = sorted[0];
  const issue = allIssues.find((i) => i.number === number);
  const target = issue?.title ? `#${number} ${issue.title}` : `#${number}`;
  return { number, target };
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
  const mergedIssue = mergedIssueNumber
    ? allIssues.find((i) => i.number === mergedIssueNumber)
    : null;
  if (mergedIssueNumber) {
    closedSet.add(mergedIssueNumber);
    if (mergedIssue && mergedIssue.state === "OPEN") {
      console.log(`Closing linked issue #${mergedIssueNumber} (still OPEN after merge).`);
      gh([
        "issue",
        "close",
        String(mergedIssueNumber),
        "--comment",
        "Closed automatically upon merge into base branch.",
      ]);
      try {
        gh([
          "issue",
          "edit",
          String(mergedIssueNumber),
          "--remove-label=review",
          "--remove-label=in-progress",
          "--remove-label=changes-requested",
        ]);
      } catch {
        // Ignore errors if labels are not present
      }
    }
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

  const next = selectNextUnblocked(unblocked, allIssues);
  if (next) {
    console.log(`Dispatching implementer.yml for newly unblocked ${next.target}`);
    gh([
      "workflow",
      "run",
      "implementer.yml",
      "-f",
      "reason=unblocked",
      "-f",
      `target=${next.target}`,
      "-f",
      `target_number=${next.number}`,
    ]);
  }

  // 2. Check if the merged issue belongs to a parent Epic and whether all child issues are closed
  if (!mergedIssueNumber) return;

  const repo = process.env.GITHUB_REPOSITORY || "";
  let epicNumber = parseParentEpic(mergedIssue?.body || "");

  if (!epicNumber && repo) {
    try {
      const parent = gh(["api", `repos/${repo}/issues/${mergedIssueNumber}/parent`, "--jq", ".number"], false);
      if (parent) epicNumber = Number(parent);
    } catch {
      // No native parent sub-issue linked
    }
  }

  if (!epicNumber) {
    console.log("No parent Epic referenced on merged issue.");
    return;
  }

  const childMap = new Map();
  if (repo) {
    try {
      const subIssues = gh(["api", `repos/${repo}/issues/${epicNumber}/sub_issues`, "--paginate"], true) || [];
      for (const sub of subIssues) {
        childMap.set(sub.number, {
          number: sub.number,
          state: String(sub.state || "").toUpperCase(),
        });
      }
    } catch {
      // Fallback to body-based Epic matching below
    }
  }
  for (const i of allIssues) {
    if (i.number !== epicNumber && parseParentEpic(i.body || "") === epicNumber && !childMap.has(i.number)) {
      childMap.set(i.number, { number: i.number, state: i.state });
    }
  }

  const epicChildren = [...childMap.values()];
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

    const epicBranch = findEpicBranch(epicNumber);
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
