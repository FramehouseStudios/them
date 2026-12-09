import { inferScreenplayTask } from "./prompt_assembly.js";

function trimToString(value = "", maxLength = 8_000) {
  return String(value ?? "").trim().slice(0, Math.max(1, Number(maxLength || 8_000)));
}

function positiveIntegerOrZero(value) {
  const parsed = Number(value);
  if (!Number.isFinite(parsed) || parsed <= 0) return 0;
  return Math.round(parsed);
}

function hasContextValue(value) {
  if (Array.isArray(value)) return value.some((item) => trimToString(item, 240));
  if (value && typeof value === "object") return Object.keys(value).length > 0;
  return Boolean(trimToString(value, 240));
}

function normalizeScreenplayTarget(value = "") {
  const normalized = trimToString(value, 80).toLowerCase();
  if (normalized === "page") return "page";
  if (normalized === "voicepin" || normalized === "voice_pin") return "voice_pin";
  return "";
}

function requestsFinalStudioVoiceRouting(req) {
  const body = req?.body || {};
  const header = req?.get?.("x-talk-route-from-final-transcript") ||
    req?.headers?.["x-talk-route-from-final-transcript"];
  const source = trimToString(body.screenplayPromptSource ?? body.screenplay_prompt_source ?? body.promptSource, 16);
  const hasExplicitTarget = [
    body.screenplayTarget,
    body.screenplay_target,
    body.target,
    body.studio_screenplay_target,
    body.studioScreenplayTarget,
  ].some((value) => normalizeScreenplayTarget(value));
  return header === "1" && Boolean(trimToString(req?.authUser?.id, 96)) &&
    source.toLowerCase() === "voice" && !hasExplicitTarget;
}

// Original Studio refusal policy (ba8e808c): dialogue inside quotes is screenplay content.
const QUOTED_TEXT = /"[^"\n]*"|“[^”\n]*”|‘(?:[^’\n]|(?<=\w)’(?=\w))*?’(?!\w)|(?<!\w)'(?:[^'\n]|(?<=\w)'(?=\w))*?'(?!\w)/gu;

function studioVoiceCommandText(transcript) {
  return trimToString(transcript, 8_000)
    .replace(QUOTED_TEXT, "[quoted]")
    .replace(/[’‘]/g, "'")
    .replace(/^(?:(?:hey[ ,]+)?clementine[.,:;!? ]+)?(?:(?:(?:can|could|would|will) you|i (?:want|need) you to)\s+)?(?:please[, ]+)?/i, "");
}

// Listen for the writer withdrawing the work itself, even if STT drops the
// clause separator. A longer constraint such as “in all caps” still permits writing.
const WRITING_TARGET = /(?:it|that|this|anything|on the page|(?:(?:the|a|an|any|another|my|our|this|that)\s+)?(?:(?:opening|first|next|final|last)\s+)?(?:(?:film\s+)?scenes?|pages?|screenplays?|scripts?))/;
const WRITING_WITHDRAWAL = new RegExp(String.raw`\b(?:don't|do not)\s+(?:write|draft|generate)(?:\s+${WRITING_TARGET.source})?(?:\s+(?:now|yet|for now|after all))?(?=\s*(?:[.!?,;]|$)|\s+(?:because|instead|until)\b)`, "gi");

function hasVoiceCommandCorrection(text) {
  const reportedWords = /\b(?:say|says|said|saying|whispers?|whispered|shouts?|shouted|replies|replied|(?:tell|tells|told|telling)\s+[\p{L}'-]+|titled|named|called)\s*[:,]?\s*(?:(?:wait|please)\s*[:,]?\s*)?$/iu;
  for (const withdrawal of text.matchAll(WRITING_WITHDRAWAL)) {
    if (!reportedWords.test(text.slice(0, withdrawal.index))) return true;
  }
  const finalWithdrawal = /\b(?:never\s*mind|scratch that)\s*[.!?]*$/i.exec(text);
  if (finalWithdrawal) {
    const lead = text.slice(0, finalWithdrawal.index).trimEnd();
    if (!reportedWords.test(lead)) return true;
    text = lead;
  }
  const clauses = text.split(/(?:[.!?;,]+|\b(?:but|instead|actually|sorry|wait|on second thought)\b)\s*/i);
  const cancellation = /^(?:never\s*mind|scratch that|cancel (?:it|that)|not yet|stop (?:writing|drafting)|(?:let's )?just (?:talk|brainstorm|discuss))\b/i;
  const holdWriting = /^hold off(?:$|\s+(?:for now|on (?:writing|drafting|the page|the scene|the screenplay))\b)/i;
  const insertionAction = /^(?:insert|add|start|do|put) (?:it|that|this|anything|the (?:page|scene|screenplay))\b/i;
  return clauses.slice(1).some((clause) => {
    const instruction = clause.trim().replace(/^please\s+/i, "");
    if (cancellation.test(instruction) || holdWriting.test(instruction)) return true;
    const refusal = /^(?:don't|do not)\b\s*(.*)$/i.exec(instruction);
    return Boolean(refusal && (!refusal[1] || insertionAction.test(refusal[1])));
  });
}

function isDirectStudioPageCommand(transcript) {
  const text = studioVoiceCommandText(transcript);
  const action = /^(?:write|draft)\s+(?:(?:me|us)\s+)?/i.exec(text);
  if (!action || hasVoiceCommandCorrection(text)) return false;
  const target = text.slice(action[0].length);
  const sceneOrPage = /^(?:(?:the|a|an|my|our|this|another)\s+)?(?:(?:opening|first|next)\s+)?(?:(?:film\s+)?scene|page)\b/i;
  const storyOnPage = /^(?:my|our|this|that|the|an?)\s+(?:story|idea)\s+(?:(?:on|onto) the page|as a (?:film scene|scene|screenplay)|in screenplay format)\b/i;
  // Screenplay outlines and reviews are separate requests. Match the work itself or its premise.
  const screenplay = /^(?:(?:a|the|my|our|this|another)\s+)?screenplay\b(?=\s*(?:[.!?]|$)|\s+(?:about|where|in which|set in|based on|featuring)\b)/i;
  const match = sceneOrPage.exec(target) || storyOnPage.exec(target) || screenplay.exec(target);
  if (!match) return false;
  const remainder = target.slice(match[0].length);
  const asksForDiscussion = /^\s+(?:(?:as|like|for)\s+(?:(?:a|an)\s+)?)?(?:(?:hypothetical|sample)\s+)?(?:heading|title|number|outline|summary|synopsis|breakdown|example|exercise|idea|question|analysis|description)\b/i;
  const hypotheticalRequest = /\bif (?:i|we) (?:asked|wanted|were to ask) (?:you|for)\b/i;
  const asksForAChoice = /\bor should (?:we|i|you)\b/i;
  return !asksForDiscussion.test(remainder) && !hypotheticalRequest.test(remainder) && !asksForAChoice.test(remainder);
}

function isDirectStudioShortFilmCommand(transcript) {
  const text = studioVoiceCommandText(transcript);
  return /^(?:(?:i (?:want|need) to|let's)\s+)?(?:write|draft)\s+(?:a|my|our|the)\s+short[ -]film\b/i.test(text) &&
    !hasVoiceCommandCorrection(text);
}

function textFromRequest(input = {}) {
  if (!input || typeof input !== "object") return "";
  return [
    input.screenplay_generation_transcript,
    input.screenplayGenerationTranscript,
    input.client_transcript,
    input.clientTranscript,
    input.debug_transcript,
    input.debugTranscript,
    input.transcript,
    input.user_message,
    input.userMessage,
    input.user_input,
    input.userInput,
    input.screenplay_task_hint,
    input.screenplayTaskHint,
    input.prompt,
    input.input,
    input.text,
  ]
    .map((value) => trimToString(value, 2_000))
    .filter(Boolean)
    .join("\n")
    .slice(0, 8_000);
}

function requestedPageCountFromRequest(input = {}, task = null) {
  const explicit = positiveIntegerOrZero(
    input?.screenplayTargetPages ??
    input?.screenplay_target_pages ??
    input?.targetPages ??
    input?.target_pages ??
    input?.pageBatch ??
    input?.page_batch
  );
  if (explicit > 0) return explicit;
  const taskPages = positiveIntegerOrZero(
    task?.requestedPages ??
    task?.requested_pages ??
    task?.pageBatch ??
    task?.page_batch
  );
  return taskPages > 0 ? taskPages : 0;
}

function hasLiveScreenplayContext(input = {}) {
  if (!input || typeof input !== "object") return false;
  return [
    input.screenplayDraftExcerpt,
    input.screenplay_draft_excerpt,
    input.draftExcerpt,
    input.draft_excerpt,
    input.screenplayAnchorSceneLabel,
    input.screenplay_anchor_scene_label,
    input.anchorSceneLabel,
    input.screenplayAnchorScriptNodeId,
    input.screenplay_anchor_script_node_id,
    input.anchorScriptNodeId,
    input.screenplayAct,
    input.screenplay_act,
    input.act,
    input.screenplayCurrentBeat,
    input.screenplay_current_beat,
    input.currentBeat,
    input.screenplaySceneObjective,
    input.screenplay_scene_objective,
    input.sceneObjective,
    input.screenplaySceneSummary,
    input.screenplay_scene_summary,
    input.sceneSummary,
    input.screenplayFeatureSequence,
    input.screenplay_feature_sequence,
    input.featureSequence,
    input.screenplayFeatureObligation,
    input.screenplay_feature_obligation,
    input.featureObligation,
    input.screenplayActPressureState,
    input.screenplay_act_pressure_state,
    input.actPressureState,
    input.act_pressure_state,
    input.screenplayCharacterArcState,
    input.screenplay_character_arc_state,
    input.characterArcState,
    input.character_arc_state,
    input.screenplayLastSceneOutcome,
    input.screenplay_last_scene_outcome,
    input.lastSceneOutcome,
    input.last_scene_outcome,
    input.screenplayNextScenePlan,
    input.screenplay_next_scene_plan,
    input.nextScenePlan,
    input.next_scene_plan,
    input.screenplayNextThreeTurns,
    input.screenplay_next_three_turns,
    input.nextThreeTurns,
    input.next_three_turns,
    input.screenplayActThreePayoffPath,
    input.screenplay_act_three_payoff_path,
    input.actThreePayoffPath,
    input.act_three_payoff_path,
    input.screenplayUnresolvedStoryThreads,
    input.screenplay_unresolved_story_threads,
    input.unresolvedStoryThreads,
    input.unresolved_story_threads,
    input.screenplayCharacterArcTurns,
    input.screenplay_character_arc_turns,
    input.characterArcTurns,
    input.character_arc_turns,
    input.screenplayImageMotifs,
    input.screenplay_image_motifs,
    input.imageMotifs,
    input.image_motifs,
    input.visualMotifs,
    input.visual_motifs,
    positiveIntegerOrZero(input.screenplayPageCount ?? input.screenplay_page_count ?? input.pageCount ?? input.page_count) > 0
      ? "page-count"
      : "",
  ].some(hasContextValue);
}

function hasProjectScreenplayContext(input = {}) {
  if (!input || typeof input !== "object") return false;
  return [
    input.screenplayProjectId,
    input.screenplay_project_id,
    input.projectId,
    input.project_id,
    input.screenplayDocumentRevisionId,
    input.screenplay_document_revision_id,
    input.versionId,
    input.version_id,
  ].some(hasContextValue);
}

function hasPageWritingCue(lowerText = "") {
  if (!lowerText) return false;
  const pageNumberToken = "(?:\\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|twenty)";
  return [
    /\bfeature[- ]film screenplay pages\b/,
    /\bscreenplay\s+(?:pages?|format|text)\b/,
    /\bfountain\s+(?:pages?|format|text)\b/,
    new RegExp(`\\b(?:next|another|first|final|last)\\s+${pageNumberToken}\\s+pages?\\b`),
    new RegExp(`\\b${pageNumberToken}\\s*(?:-|to|\\u2013|\\u2014)\\s*${pageNumberToken}\\s+pages?\\b`),
    /\b(?:write|draft|continue|generate|give me|do|finish|complete)\b[\s\S]{0,90}\b(?:pages?|scene|sequence|screenplay|script|fountain)\b/,
    /\b(?:rewrite|revise|polish|punch up|punch-up|tighten|replace)\b[\s\S]{0,90}\b(?:scene|passage|pages?|dialogue|exchange|screenplay|script)\b/,
    /\b(?:next page|next scene|keep writing|keep going|take it from here|continue from here)\b/,
  ].some((pattern) => pattern.test(lowerText));
}

function hasFeaturePageWritingCue(lowerText = "") {
  if (!lowerText) return false;
  return /\b(?:write|draft|continue|finish|complete)\b[\s\S]{0,120}\b(?:act|feature|film|movie|screenplay|script|final sequence|finale)\b/.test(lowerText);
}

function hasActAwareWritingCue(lowerText = "") {
  if (!lowerText) return false;
  const actOrSequence = "(?:act\\s*(?:i|ii|iii|1|2|3|one|two|three)|first act|second act|third act|final act|act two|act three|midpoint|all[- ]is[- ]lost|break into three|final sequence|finale|climax|sequence)";
  return [
    new RegExp(`\\b(?:write|draft|continue|finish|complete|rewrite|revise|polish|tighten|punch up|punch-up|make|start|open)\\b[\\s\\S]{0,120}\\b${actOrSequence}\\b`),
    new RegExp(`\\b${actOrSequence}\\b[\\s\\S]{0,120}\\b(?:write|draft|continue|finish|complete|rewrite|revise|polish|tighten|punch up|punch-up|make|start|open|pages?)\\b`),
    new RegExp(`\\b(?:take|move|push|carry|drive)\\b[\\s\\S]{0,100}\\b(?:into|through|toward|towards)\\b[\\s\\S]{0,100}\\b${actOrSequence}\\b`),
  ].some((pattern) => pattern.test(lowerText));
}

function shouldAutoRouteTaskToPage({
  task,
  lowerText,
  hasLiveContext,
  hasProjectContext,
  requestedPages,
}) {
  const intent = trimToString(task?.intent, 80);
  if (!intent) return false;
  if (requestedPages > 0) return true;
  const hasPageCue = hasPageWritingCue(lowerText);
  const hasActCue = hasActAwareWritingCue(lowerText);
  if (["write_scene", "rewrite_scene", "continue_script"].includes(intent)) {
    return hasPageCue || hasLiveContext || (hasProjectContext && hasActCue);
  }
  if (intent === "dialogue_punchup") {
    return hasLiveContext || hasPageCue || (hasProjectContext && hasActCue);
  }
  if (intent === "finish_feature") {
    return (
      hasLiveContext && (hasPageCue || hasFeaturePageWritingCue(lowerText) || hasActCue)
    ) || (
      hasProjectContext && (hasPageCue || hasActCue)
    );
  }
  return false;
}

function inferScreenplayTargetFromRequest(input = {}) {
  if (!input || typeof input !== "object") return "";
  const text = textFromRequest(input);
  if (!text) {
    return positiveIntegerOrZero(
      input.screenplayTargetPages ??
      input.screenplay_target_pages ??
      input.targetPages ??
      input.target_pages
    ) > 0 ? "page" : "";
  }
  const task = inferScreenplayTask(text);
  const requestedPages = requestedPageCountFromRequest(input, task);
  const lowerText = text.toLowerCase();
  if (
    shouldAutoRouteTaskToPage({
      task,
      lowerText,
      hasLiveContext: hasLiveScreenplayContext(input),
      hasProjectContext: hasProjectScreenplayContext(input),
      requestedPages,
    })
  ) {
    return "page";
  }
  return "";
}

function resolveScreenplayTargetFromRequest(input = {}) {
  if (!input || typeof input !== "object") return "";
  const explicit = normalizeScreenplayTarget(
    input.screenplayTarget ??
    input.screenplay_target ??
    input.target ??
    ""
  );
  return explicit || inferScreenplayTargetFromRequest(input);
}

export {
  inferScreenplayTargetFromRequest,
  isDirectStudioPageCommand,
  isDirectStudioShortFilmCommand,
  normalizeScreenplayTarget,
  requestsFinalStudioVoiceRouting,
  resolveScreenplayTargetFromRequest,
};
