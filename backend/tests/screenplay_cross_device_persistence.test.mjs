import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";

import {
  apiRequest,
  startBackend,
} from "./helpers/backend_test_server.mjs";

function authHeaders(token) {
  return { Authorization: `Bearer ${token}` };
}

async function signup(server, email, password, displayName) {
  const response = await apiRequest(server, "/auth/signup", {
    method: "POST",
    json: {
      email,
      password,
      display_name: displayName,
    },
  });
  assert.equal(response.status, 201, response.text);
  return String(response.json?.access_token || response.json?.token || "");
}

async function login(server, email, password) {
  const response = await apiRequest(server, "/auth/login", {
    method: "POST",
    json: { email, password },
  });
  assert.equal(response.status, 200, response.text);
  return String(response.json?.access_token || response.json?.token || "");
}

test("[screenplay-cross-device] iPhone save restores on desktop after backend restart", async () => {
  let server = await startBackend({ env: { REQUIRE_USER_AUTH: "true" } });
  const dataDir = server.dataDir;
  const stamp = randomUUID().replace(/-/g, "");
  const email = `cross-device-${stamp}@example.test`;
  const password = `Cross-device-${stamp}-aA1!`;
  const projectId = `cross-device-${stamp.slice(0, 12)}`;
  const firstDraft = "  \tINT. EDIT SUITE - NIGHT\r\n\r\nThe desktop timeline waits.\t \r\n";
  const iPhoneDraft = `${firstDraft}\n\nEXT. FERRY DOCK - DAWN\n\nMARA saves the scene from her phone.`;
  let firstVersionId = "";
  let iPhoneVersionId = "";

  try {
    const firstToken = await signup(server, email, password, "Cross Device Writer");
    const firstHeaders = authHeaders(firstToken);
    const created = await apiRequest(server, "/screenplay/projects", {
      method: "POST",
      headers: firstHeaders,
      json: {
        project_id: projectId,
        title: "Cross Device Feature",
        activate: true,
      },
    });
    assert.equal(created.status, 201, created.text);

    const firstSave = await apiRequest(server, `/screenplay/projects/${projectId}/version`, {
      method: "POST",
      headers: firstHeaders,
      json: {
        draft: firstDraft,
        source: "studio_manual",
        conflict_strategy: "reject_if_stale",
        client_request_id: "desktop-seed-save",
      },
    });
    assert.equal(firstSave.status, 201, firstSave.text);
    assert.equal(firstSave.json?.version?.draft, firstDraft, "Save exactly the submitted writer text.");
    firstVersionId = String(firstSave.json?.version_id || "");
    assert.ok(firstVersionId);

    const iPhoneToken = await login(server, email, password);
    const iPhoneSave = await apiRequest(server, `/screenplay/projects/${projectId}/version`, {
      method: "POST",
      headers: authHeaders(iPhoneToken),
      json: {
        draft: iPhoneDraft,
        source: "studio_clementine_page_write",
        base_version_id: firstVersionId,
        conflict_strategy: "reject_if_stale",
        client_request_id: "iphone-durable-save",
      },
    });
    assert.equal(iPhoneSave.status, 201, iPhoneSave.text);
    assert.equal(iPhoneSave.json?.version?.draft, iPhoneDraft);
    iPhoneVersionId = String(iPhoneSave.json?.version_id || "");
    assert.ok(iPhoneVersionId);
  } finally {
    const stopped = await server.stop();
    assert.equal(stopped.forced, false, "backend should drain before restart");
  }

  server = await startBackend({ dataDir, env: { REQUIRE_USER_AUTH: "true" } });
  try {
    const desktopToken = await login(server, email, password);
    const desktopHeaders = authHeaders(desktopToken);
    const list = await apiRequest(server, "/screenplay/projects?include_versions=0&include_drafts=0", {
      headers: desktopHeaders,
    });
    assert.equal(list.status, 200, list.text);
    assert.equal(list.json?.screenplay_active_project_id, projectId);
    assert.ok((list.json?.screenplay_projects || []).some((project) => project.id === projectId));

    const detail = await apiRequest(
      server,
      `/screenplay/projects/${projectId}?include_drafts=1&version_limit=24`,
      { headers: desktopHeaders },
    );
    assert.equal(detail.status, 200, detail.text);
    assert.equal(detail.json?.project?.active_version_id, iPhoneVersionId);
    const restoredVersion = (detail.json?.project?.versions || [])
      .find((version) => version.id === iPhoneVersionId);
    assert.equal(restoredVersion?.draft, iPhoneDraft);
    assert.equal(restoredVersion?.client_request_id, "iphone-durable-save");

    const replay = await apiRequest(server, `/screenplay/projects/${projectId}/version`, {
      method: "POST",
      headers: desktopHeaders,
      json: {
        draft: iPhoneDraft,
        source: "studio_clementine_page_write",
        base_version_id: firstVersionId,
        conflict_strategy: "reject_if_stale",
        client_request_id: "iphone-durable-save",
      },
    });
    assert.equal(replay.status, 200, replay.text);
    assert.equal(replay.json?.status, "replayed");
    assert.equal(replay.json?.version_id, iPhoneVersionId);

    const changedReplay = await apiRequest(server, `/screenplay/projects/${projectId}/version`, {
      method: "POST", headers: desktopHeaders,
      json: { draft: iPhoneDraft + "\n", client_request_id: "iphone-durable-save" },
    });
    assert.equal(changedReplay.status, 409, "Whitespace-distinct requests must not replay an older save.");
    assert.equal(changedReplay.json?.status, "client_request_id_reused");

    const stale = await apiRequest(server, `/screenplay/projects/${projectId}/version`, {
      method: "POST",
      headers: desktopHeaders,
      json: {
        draft: `${firstDraft}\n\nA stale desktop edit.`,
        base_version_id: firstVersionId,
        conflict_strategy: "reject_if_stale",
        client_request_id: "desktop-stale-save",
      },
    });
    assert.equal(stale.status, 409, stale.text);
    assert.equal(stale.json?.server_version_id, iPhoneVersionId);

    const otherEmail = `other-${stamp}@example.test`;
    const otherToken = await signup(server, otherEmail, password, "Other Writer");
    const forbiddenRead = await apiRequest(server, `/screenplay/projects/${projectId}`, {
      headers: authHeaders(otherToken),
    });
    assert.equal(forbiddenRead.status, 404, forbiddenRead.text);
  } finally {
    const stopped = await server.stop();
    assert.equal(stopped.forced, false, "restarted backend should drain cleanly");
  }
});

test("[screenplay-cross-device] first page and identical follow-up keep distinct write links across restart", async () => {
  const env = { REQUIRE_USER_AUTH: "true", OPENAI_API_KEY: "", REALTIME_PROVIDER: "stub" };
  let server = await startBackend({ env });
  const email = randomUUID() + "@example.test";
  const password = "Train-" + randomUUID() + "-aA1!";
  const projectId = "project-" + randomUUID();
  const prefix = "rt-" + randomUUID();
  const draft = "INT. TRAIN - DAY\n\nThe doors open.\n";
  try {
    const headers = authHeaders(await signup(server, email, password, "Writer"));
    const post = (path, json) => apiRequest(server, path, { method: "POST", headers, json });
    const project = await post("/screenplay/projects", { project_id: projectId, title: "Train" });
    assert.equal(project.status, 201);
    const version = await post("/screenplay/projects/" + projectId + "/version", {
      draft, source: "studio_first_turn_auto_create", client_request_id: "first-" + randomUUID(),
      conflict_strategy: "reject_if_stale",
    });
    assert.equal(version.json?.version?.draft, draft);
    const turns = [];
    for (const suffix of ["a", "b"]) {
      const request_id = prefix + "-" + suffix;
      const studio = {
        screenplay_project_id: projectId, screenplay_prompt_source: "typed", screenplay_target: "page",
        screenplay_write_id: "write-" + randomUUID(), screenplay_inserted_text: draft,
      };
      const body = { transcript: "Continue.", reply: draft, request_id, studio };
      const result = await post("/realtime/turn_commit", body);
      assert.equal(result.status, 201);
      const replay = await post("/realtime/turn_commit", body);
      assert.equal(replay.json?.turn_id, result.json.turn_id);
      turns.push({ request_id, studio, ack: result.json.request_id, turn: result.json.turn_id, body });
    }
    await server.stop();
    server = await startBackend({ env, dataDir: server.dataDir });
    const read = (token) => apiRequest(server, "/history?screenplayProjectId=" + projectId, { headers: authHeaders(token) });
    const token = await login(server, email, password);
    const retry = (json) => apiRequest(server, "/realtime/turn_commit", { method: "POST", headers: authHeaders(token), json });
    const changed = await retry({ ...turns[0].body, reply: "Different words." });
    assert.equal(changed.status, 409);
    const recovered = await retry(turns[0].body);
    assert.equal(recovered.json.turn_id, turns[0].turn);
    const restored = await read(token);
    assert.equal(restored.status, 200);
    const rows = restored.json.threads;
    assert.equal(rows.length, 2);
    for (const { request_id, studio, ack } of turns) {
      const row = rows.find(r => r.screenplay_write_id === studio.screenplay_write_id);
      assert.equal(row?.request_id, request_id);
      assert.equal(ack, request_id);
      assert.equal(row.screenplay_project_id, projectId);
      assert.equal(row.screenplay_inserted_text, draft.trim());
    }
    const other = await read(await signup(server, randomUUID() + "@example.test", password, "Other"));
    assert.deepEqual(other.json.threads, []);
  } finally {
    await server.stop();
  }
});
