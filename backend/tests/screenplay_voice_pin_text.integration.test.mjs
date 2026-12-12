import assert from "node:assert/strict";
import { test } from "node:test";
import { apiRequest, startBackend } from "./helpers/backend_test_server.mjs";
import { createScreenplayModelServices } from "../services/screenplay_model.js";

const text = "  Can you help?\r\nCafe\u0301 🌙  ";
const limitText = " " + "a".repeat(2395) + "🌙\r\n";
const exchanges = [
  { id: "pin", target: "voicePin", prompt: "Moved", development_text: text },
  { id: "limit", target: "voicePin", prompt: "Moved", developmentText: limitText },
  { id: "page", target: "page", prompt: "Page", development_text: text },
  { id: "over", target: "voicePin", prompt: "Older client", development_text: "x".repeat(2401) },
];
const expected = [text, limitText, text.trim().replace(/\r\n/g, "\n"), "x".repeat(2400)];

test("stored model preserves Voice Pin bytes within the existing limit", () => {
  assert.equal(limitText.length, 2400);
  const model = createScreenplayModelServices();
  const result = model.normalizeStoredScreenplayStudioAskNoteHistory(exchanges);
  assert.deepEqual(result.map(e => e.developmentText), expected);
});

test("Studio project returns the same pin after saving and restarting", async () => {
  let server = await startBackend();
  const dataDir = server.dataDir;
  const account = { email: "pin@example.test", password: "Only-For-This-Test123!", display_name: "Writer" };
  try {
    const signup = await apiRequest(server, "/auth/signup", { method: "POST", json: account });
    assert.equal(signup.status, 201);
    const write = await apiRequest(server, "/screenplay/projects", {
      method: "POST", headers: { Authorization: `Bearer ${signup.json.access_token || signup.json.token}` },
      json: { project_id: "pin-test", title: "Studio", studio_ask_note_history: exchanges },
    });
    assert.equal(write.status, 201);
    assert.equal((await server.stop()).forced, false);
    server = null;
    server = await startBackend({ dataDir });
    const login = await apiRequest(server, "/auth/login", { method: "POST", json: account });
    assert.equal(login.status, 200);
    const read = await apiRequest(server, "/screenplay/projects/pin-test", {
      headers: { Authorization: `Bearer ${login.json.access_token || login.json.token}` },
    });
    assert.equal(read.status, 200);
    assert.deepEqual(read.json.project.studio_ask_note_history.map(e => e.development_text), expected);
  } finally {
    if (server) await server.stop();
  }
});
