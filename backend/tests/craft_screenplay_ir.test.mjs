import assert from "node:assert/strict";
import { test } from "node:test";

import { parseScreenplayToScenes } from "../lib/craft_screenplay_ir.js";

test("four authored pages locate four scenes at their original source lines", () => {
  const lines = [
    "INT. ROOM A - DAY", "She arrives.", "", "===", "",
    "EXT. ROAD - DAY", "She waits.", "====",
    "INT. ROOM B - DAY", "She listens.", "", "===", "",
    "EXT. PARK - DAY", "She leaves.", "===", "",
  ];
  const scenes = parseScreenplayToScenes({ text: lines.join("\r\n") });
  assert.deepEqual(scenes.map(({ id, lineStart, lineEnd, pageStart, pageEnd }) =>
    [id, lineStart, lineEnd, pageStart, pageEnd]), [
    ["scene-0001", 1, 2, 1, 1],
    ["scene-0002", 6, 7, 2, 2],
    ["scene-0003", 9, 10, 3, 3],
    ["scene-0004", 14, 15, 4, 4],
  ]);
  assert.ok(scenes.every(scene => scene.pageBasis === "fountain-page-breaks"));
});

test("a break within a scene starts a fresh line budget and retains the same scene", () => {
  const text = ["===", "", "INT. ATRIUM - DAWN", "She waits.", "", "The clock ticks.",
    "", "====", "", "===", "", "She leaves.", "===", ""].join("\n");
  const [scene, ...others] = parseScreenplayToScenes({ text }, { linesPerPage: 3 });
  assert.equal(others.length, 0);
  assert.equal(scene.lineStart, 3);
  assert.equal(scene.lineEnd, 12);
  assert.equal(scene.pageStart, 1);
  assert.equal(scene.pageEnd, 3);
  assert.match(scene.text, /She waits\./);
  assert.ok(scene.text.endsWith("She leaves."));
});

test("a headingless scene spans authored pages; empty break sections add no scene or page", () => {
  const [scene] = parseScreenplayToScenes({ text: "===\n   \nA light flashes.\n===\nIt fades.\n===\n===" });
  assert.deepEqual([scene.id, scene.lineStart, scene.lineEnd, scene.pageStart, scene.pageEnd],
    ["scene-0001", 3, 5, 1, 2]);
  assert.deepEqual(parseScreenplayToScenes({ text: "===\n\n====\n" }), []);
});

test("without standalone breaks, the original physical-line estimate and line bounds apply", () => {
  const [scene] = parseScreenplayToScenes({ text: "\nA light flashes.\n === \n===.\n==\nIt fades.\n" },
    { linesPerPage: 2 });
  assert.deepEqual([scene.lineStart, scene.lineEnd, scene.pageStart, scene.pageEnd, scene.pageBasis],
    [1, 6, 1, 3, "estimated-from-lines"]);
});
