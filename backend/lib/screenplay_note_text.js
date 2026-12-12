export function normalizeScreenplayMultilineSnippet(value, maxChars = 2400) {
  return String(value || "")
    .replace(/\r\n/g, "\n")
    .replace(/\r/g, "\n")
    .trim()
    .slice(0, Math.max(0, Number(maxChars || 0)));
}

export function studioNoteDevelopmentText(raw, target) {
  if (target === "voicePin" && typeof raw === "string" && raw.length <= 2400) {
    return raw.trim() ? raw : "";
  }
  return normalizeScreenplayMultilineSnippet(raw, 2400);
}
