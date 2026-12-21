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
