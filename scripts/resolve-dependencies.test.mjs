import test from "node:test";
import assert from "node:assert/strict";
import {
  parseDependencies,
  parseParentEpic,
  parseClosingIssue,
  findUnblockedIssues,
  parseEpicBranchFromLsRemote,
  selectNextUnblocked,
  parsePrNumberFromUrl,
} from "./resolve-dependencies.mjs";

test("parseDependencies extracts single and multiple dependencies", () => {
  const body = `
    Epic: #5
    Depends on #10, #11
    - Blocked by: #12
  `;
  assert.deepEqual(parseDependencies(body), [10, 11, 12]);
});

test("parseParentEpic extracts parent epic number", () => {
  assert.equal(parseParentEpic("Epic: #42\nSome text"), 42);
  assert.equal(parseParentEpic("Parent Epic: #7"), 7);
  assert.equal(parseParentEpic("Part of #145\nSome details"), 145);
  assert.equal(parseParentEpic("- Part of: #99"), 99);
  assert.equal(parseParentEpic("No epic here"), null);
});

test("parseEpicBranchFromLsRemote resolves semantic and legacy epic branches", () => {
  const semanticOut = "abc123\trefs/heads/epic/420-unrelated\ndef456\trefs/heads/epic/42-workout-sync\n";
  assert.equal(parseEpicBranchFromLsRemote(semanticOut, 42), "epic/42-workout-sync");

  const legacyOut = "abc123\trefs/heads/epic/42\n";
  assert.equal(parseEpicBranchFromLsRemote(legacyOut, 42), "epic/42");

  assert.equal(parseEpicBranchFromLsRemote("", 42), "epic/42");
});

test("parseClosingIssue extracts linked issue from PR body", () => {
  assert.equal(parseClosingIssue("Implements feature\n\nCloses #19"), 19);
  assert.equal(parseClosingIssue("Fixes #3"), 3);
  assert.equal(parseClosingIssue("No link"), null);
});

test("findUnblockedIssues returns only issues whose dependencies are all closed", () => {
  const blocked = [
    { number: 20, body: "Depends on #10" },
    { number: 21, body: "Depends on #10, #11" },
    { number: 22, body: "No explicit dependency listed" },
  ];
  const closed = new Set([10]);
  assert.deepEqual(findUnblockedIssues(blocked, closed), [20]);

  closed.add(11);
  assert.deepEqual(findUnblockedIssues(blocked, closed), [20, 21]);
});

test("selectNextUnblocked picks lowest issue number and formats target", () => {
  assert.equal(selectNextUnblocked([], []), null);

  const allIssues = [
    { number: 294, title: "Integrate graph" },
    { number: 292, title: "Redesign Library" },
    { number: 293, title: "Redesign Editor" },
  ];
  assert.deepEqual(selectNextUnblocked([294, 293, 292], allIssues), {
    number: 292,
    target: "#292 Redesign Library",
  });
  assert.deepEqual(selectNextUnblocked([50], []), {
    number: 50,
    target: "#50",
  });
});

test("parsePrNumberFromUrl extracts PR number from GitHub PR URLs", () => {
  assert.equal(parsePrNumberFromUrl("https://github.com/abels-lab/FitLog/pull/323"), 323);
  assert.equal(parsePrNumberFromUrl("https://github.com/o/r/pull/42/files"), 42);
  assert.equal(parsePrNumberFromUrl("https://github.com/o/r/pull/99?w=1"), 99);
  assert.equal(parsePrNumberFromUrl("not-a-pr-url"), null);
  assert.equal(parsePrNumberFromUrl(""), null);
});
