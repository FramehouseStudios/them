import assert from "node:assert/strict";
import { test } from "node:test";

process.env.RUN_SERVER = "0";
process.env.OPENAI_API_KEY ||= "test-openai-key";
process.env.REALTIME_PROVIDER ||= "stub";

import {
  isDirectStudioPageCommand,
  isDirectStudioShortFilmCommand,
  resolveScreenplayTargetFromRequest,
} from "../lib/screenplay_turn_target.js";

const { sanitizeStudioTurnMetadata } = await import("../index.js");

test("[screenplay-turn-target] infers page target for continuation with live draft context", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    clientTranscript: "Keep writing from here into the next scene.",
    screenplayProjectId: "feature-1",
    screenplayDraftExcerpt: "INT. MOTEL ROOM - NIGHT\n\nJUNE pockets the receipt.",
  }), "page");
});

test("[screenplay-turn-target] infers page target for feature page batches", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Write the next ten pages of act two.",
    screenplayAct: "Act II",
    screenplayDraftExcerpt: "INT. COURTHOUSE HALLWAY - NIGHT\n\nMARA stops walking.",
  }), "page");
});

test("[screenplay-turn-target] infers page target from restored feature memory compass", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    clientTranscript: "Continue from the remembered turn into the next page.",
    screenplayProjectId: "feature-1",
    screenplayNextThreeTurns: [
      "Father names the lie.",
      "Mara chooses public exposure.",
    ],
    screenplayActPressureState: "Act II must turn evidence into a public cost.",
  }), "page");
});

test("[screenplay-turn-target] infers page target for act-aware rewrite with project context", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Rewrite the Act II midpoint so the father reveal corners Mara.",
    screenplayProjectId: "feature-1",
  }), "page");
});

test("[screenplay-turn-target] infers page target for act transition language with project context", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Take us into act three from the all-is-lost aftermath.",
    screenplayProjectId: "feature-1",
  }), "page");
});

test("[screenplay-turn-target] infers page target from target page count even without transcript", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    screenplayTargetPages: 8,
    screenplayAct: "Act III",
  }), "page");
});

test("[screenplay-turn-target] explicit voice pin wins over page inference", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    screenplayTarget: "voice_pin",
    transcript: "Write the next ten pages of act two.",
    screenplayAct: "Act II",
    screenplayDraftExcerpt: "INT. COURTHOUSE HALLWAY - NIGHT\n\nMARA stops walking.",
  }), "voice_pin");
});

test("[screenplay-turn-target] does not auto-write pages for scene doctor notes", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Scene doctor this and tell me what's not working.",
    screenplayDraftExcerpt: "INT. MOTEL ROOM - NIGHT\n\nJUNE pockets the receipt.",
  }), "");
});

test("[screenplay-turn-target] does not auto-write pages for act-aware scene doctor notes", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Scene doctor act two and tell me why it drags.",
    screenplayProjectId: "feature-1",
    screenplayNextThreeTurns: ["Mara loses the public case."],
  }), "");
});

test("[screenplay-turn-target] does not auto-write broad feature help without live page context", () => {
  assert.equal(resolveScreenplayTargetFromRequest({
    transcript: "Help me finish this feature film.",
    screenplayProjectId: "feature-1",
  }), "");
});

test("[screenplay-turn-target] studio metadata sanitizer uses inferred page target", () => {
  const studio = sanitizeStudioTurnMetadata({
    screenplayProjectId: "feature-1",
    clientTranscript: "Continue from here into the next page.",
    screenplayDraftExcerpt: "INT. MOTEL ROOM - NIGHT\n\nJUNE pockets the receipt.",
  });

  assert.equal(studio.screenplayProjectId, "feature-1");
  assert.equal(studio.screenplayTarget, "page");
});

test("[screenplay-turn-target] studio metadata sanitizer routes restored feature compass to page", () => {
  const studio = sanitizeStudioTurnMetadata({
    screenplayProjectId: "feature-1",
    clientTranscript: "Continue from the next remembered turn.",
    screenplayNextThreeTurns: ["Father names the lie.", "Mara chooses public exposure."],
    screenplayActThreePayoffPath: ["The affidavit pays off in open court."],
  });

  assert.equal(studio.screenplayProjectId, "feature-1");
  assert.equal(studio.screenplayTarget, "page");
  assert.deepEqual(studio.screenplayNextThreeTurns, [
    "Father names the lie.",
    "Mara chooses public exposure.",
  ]);
});

test("[screenplay-turn-target] studio metadata preserves explicit one-line replacement mode", () => {
  const studio = sanitizeStudioTurnMetadata({
    screenplayProjectId: "feature-1",
    screenplayTarget: "page",
    screenplayAnchorLine: 12,
    screenplayAnchorEndLine: 12,
    screenplayInsertionMode: "replace-selection",
  });

  assert.equal(studio.screenplayInsertionMode, "replace_selection");
  assert.equal(studio.screenplayAnchorLine, 12);
  assert.equal(studio.screenplayAnchorEndLine, 12);
});

test("[screenplay-turn-target] automatic Studio voice accepts direct scene or page commands", () => {
  for (const transcript of [
    "Write the opening scene. Two astronauts discover a movie set.",
    "Hey Clementine, could you please draft the first page?",
    "Please write us the next scene.",
    "Hey, Clementine. Could you please write a scene about two friends?",
    "Write a scene about two astronauts discovering the spacecraft is a film set.",
    "I want you to draft another page where the sound cuts out.",
    "Please write my story on the page. Two astronauts find the exit.",
    "Write this story in screenplay format.",
    "Write a screenplay about two couriers racing the tide.",
    "Clementine, could you draft a screenplay based on this story?",
    "Write the screenplay. Start in the harbour.",
    "Draft my story as a film scene. Mara opens the envelope.",
    "Could you write an idea in screenplay format?",
    "Write a film scene where the lights go out.",
    "Write the opening scene. Mara says “Actually, don’t write it.”",
    "Write a scene about Mara, but don't name the city.",
    "Write a scene about Mara, but don't add a third character.",
    "Write a scene about Mara but hold off on revealing her motive.",
    "Write a scene about Mara changing her mind about leaving home.",
    "Write the next page. Mara says, ‘Wait, do not write another scene.’",
    "Write a scene where Mara tells Vale wait do not write the next page yet.",
    "Write a scene where Mara says, don't write another scene. Then she leaves.",
    "Write the next page but don't write the scene heading in all caps.",
    "Write the next page but do not write it in first person.",
    "Write a scene where Mara tells Vale never mind.",
    "Write a scene where Mara says ‘don’t write it yet’ to Vale.",
  ]) {
    assert.equal(isDirectStudioPageCommand(transcript), true, transcript);
  }

  for (const transcript of [
    "How would you write the opening scene?",
    "I could write the opening scene.",
    "Write a story about two astronauts.",
    "How would you write this story in screenplay format?",
    "Mara says, ‘Write this story in screenplay format.’",
    "Write this story in screenplay format. Actually, don't write it.",
    "Write this idea as a film scene outline.",
    "Draft a film scene heading.",
    "Write a story about screenplay format.",
    "Write a screenplay outline about two couriers.",
    "Write a screenplay review.",
    "How would you write a screenplay about two couriers?",
    "She said, ‘Write a screenplay about two couriers.’",
    "Write a screenplay about two couriers but don't write the screenplay yet.",
    "Write a screenplay about two couriers don't write the screenplay yet",
    "Write a screenplay about two couriers. Actually, let's just talk.",
    "Clementine, don't write the opening scene.",
    "Write the opening scene. Actually, don’t write it.",
    "Write the opening scene actually don't write it.",
    "Write the opening scene as an example.",
    "Write the first scene heading.",
    "Draft the next treatment.",
    "Write the opening scene, but don’t write it yet.",
    "Write a scene about Mara never mind",
    "Write a scene about Mara don't write it yet",
    "Write the next page. Wait, do not write the next page yet.",
    "Write the first scene. Wait, do not write another scene.",
    "Draft the opening scene wait don't draft the next page yet",
    "Write a scene about Mara do not write another scene",
    "Write the next page but do not generate any pages for now",
    "Write the opening scene but don't put that on the page.",
    "Write a scene. Actually, let's just talk instead.",
    "Would you write a scene if I asked you to?",
    "Would you write a scene, or should we outline it first?",
    "Write a scene about Mara but hold off on writing for now.",
    "Write a scene as a hypothetical example.",
    "My character says, ‘Write a scene about the launch.’",
    "“Write a scene about the launch,” is what the director says.",
  ]) {
    assert.equal(isDirectStudioPageCommand(transcript), false, transcript);
  }
});

test("[screenplay-turn-target] automatic short-film routing requires a positive writing command", () => {
  assert.equal(isDirectStudioShortFilmCommand("Hey Clementine, I want to write a short film today. 15 pages."), true);
  assert.equal(isDirectStudioShortFilmCommand("How do I write a short film? 15 pages should be enough."), false);
  assert.equal(isDirectStudioShortFilmCommand("Don't write a short film today."), false);
});
