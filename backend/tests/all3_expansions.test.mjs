import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { getWriterVoiceProfile, updateWriterVoiceProfile, getLexicon } from "../lib/clementine/samantha_voice.js";
import { getSevenPointBeats, SEVEN_POINT } from "../lib/clementine/story_structure_knowledge.js";
import { revertToProvenance } from "../lib/clementine/inspector_ux.js";

describe("Studio pages, writer voice and inspector history", () => {
  it("P0 PageCurlView exists (not gated, not line-counted)", async () => {
    const fs = await import("node:fs");
    assert.ok(fs.existsSync(new URL("../../them/PageCurlView.swift", import.meta.url)));
  });
  it("P1 lexicon learn top 5 + 7-point", () => {
    const p = getWriterVoiceProfile("lex-test-" + Date.now());
    updateWriterVoiceProfile(p, { sample: "the shadow remembers the bedroom the bedroom shadow" });
    // use ownerKey path
    const key = "lex-" + Date.now();
    updateWriterVoiceProfile(key, { sample: "shadow bedroom shadow bedroom shadow" });
    const lex = getLexicon(key);
    assert.ok(lex.includes("shadow") || lex.includes("bedroom"));
    assert.ok(lex.length <= 5);
    const seven = getSevenPointBeats({ genre: "horror" });
    assert.equal(seven.framework, "7pt");
    assert.equal(seven.sevenPoint.length, 7);
    assert.equal(SEVEN_POINT.length, 7);
  });
  it("reverts the inspector history to the selected source", () => {
    const r = revertToProvenance({ history: ["user","clementine","coverage","user"], target: "clementine" });
    assert.equal(r.reverted, true);
    assert.deepEqual(r.history, ["user","clementine"]);
  });
});
