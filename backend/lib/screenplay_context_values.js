// Callers supply their own whitespace, object-field and truncation rules.
export function distinctContextItems(value, maxItems, normalize) {
  const source = Array.isArray(value) ? value : String(value ?? "").split(/\r?\n|;/);
  const out = [];
  const seen = new Set();
  for (const item of source) {
    const clean = normalize(item);
    if (!clean) continue;
    const key = clean.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(clean);
    if (out.length >= maxItems) break;
  }
  return out;
}

export function positiveIntegerOrZero(value) {
  const parsed = Number(value);
  if (!Number.isFinite(parsed) || parsed <= 0) return 0;
  return Math.round(parsed);
}

export function featureContinuityContext(sessionContext, trimContextLine) {
  return {
    featureSequence: trimContextLine(
      sessionContext.featureSequence ?? sessionContext.feature_sequence ?? sessionContext.currentSequence ?? sessionContext.current_sequence,
      220
    ),
    featureObligation: trimContextLine(
      sessionContext.featureObligation ?? sessionContext.feature_obligation ?? sessionContext.structuralObligation ?? sessionContext.structural_obligation,
      280
    ),
    actPressureState: trimContextLine(
      sessionContext.actPressureState ?? sessionContext.act_pressure_state,
      280
    ),
    characterArcState: trimContextLine(
      sessionContext.characterArcState ?? sessionContext.character_arc_state,
      280
    ),
    lastSceneOutcome: trimContextLine(
      sessionContext.lastSceneOutcome ?? sessionContext.last_scene_outcome,
      240
    ),
  };
}

export function compactActProgress(fields, pageCount, targetPages) {
  const { currentAct, currentActKey, currentSequence, currentObligation, pageProgress } = fields;
  if (!(currentAct || currentActKey || currentSequence || currentObligation ||
        pageProgress || pageCount > 0 || targetPages > 0)) return null;
  const progress = Object.fromEntries(
    Object.entries(fields).filter(([, item]) => item !== "" && item !== null && item !== undefined)
  );
  if (pageCount > 0) progress.pageCount = pageCount;
  if (targetPages > 0) progress.targetPages = targetPages;
  return progress;
}
