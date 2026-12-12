export function isFountainPageBreak(line) {
  return typeof line === "string" && /^={3,}$/.test(line);
}

// Source offsets are zero-based and end-exclusive. A hard break resets the line
// budget without counting the separator or blank padding as a printed page.
export function authoredPageRanges(lines, budget) {
  if (!lines.some(isFountainPageBreak)) return null;
  const ranges = [];
  let sectionStart = 0;
  for (let cursor = 0; cursor <= lines.length; cursor++) {
    if (cursor < lines.length && !isFountainPageBreak(lines[cursor])) continue;
    let first = sectionStart;
    let end = cursor;
    while (first < end && !lines[first].trim()) first++;
    while (end > first && !lines[end - 1].trim()) end--;
    for (let start = first; start < end; start += budget) {
      ranges.push([start, Math.min(start + budget, end)]);
    }
    sectionStart = cursor + 1;
  }
  return ranges;
}
