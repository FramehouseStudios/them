// A revision can identify a project only when the caller did not name one.
export function selectScreenplayMemoryRecord(records, projectId, revisionId, allowUnscoped = true) {
  if (!Array.isArray(records)) return null;
  if (projectId) return records.find((record) => record?.projectId === projectId) ?? null;
  if (revisionId) return records.find((record) => record?.documentRevisionId === revisionId) ?? null;
  return allowUnscoped ? records.find((record) => record && typeof record === "object") ?? null : null;
}
