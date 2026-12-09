import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { setTimeout } from "node:timers/promises";
import { createAdapterWalletPersistence } from "../lib/clementine/wallet_persistence.js";
import { createJsonPersistence } from "../lib/persistence_json.js";
import { apiRequest, startBackend } from "./helpers/backend_test_server.mjs";

const PAGE = [
  "INT. DINER - NIGHT",
  "",
  "Rain needles the front window while neon bleeds across the counter.",
  "",
  "MARA",
  "He came back with Café Minuit's key.",
  "",
  "Mara slides the key beneath a dry saucer.",
  "",
  "VALE",
  "Then he'll expect you to open the door.",
].join("\n");

const optIn = { "X-Talk-Accept-Page-Without-Audio": "1", "X-Talk-Stream": "audio" };
const automaticOptIn = { ...optIn, "X-Talk-Route-From-Final-Transcript": "1" };
const wav = fs.readFileSync(new URL("../test.wav", import.meta.url));

test("authenticated Page delivery survives synthesis failure and remains owner scoped and idempotent", { timeout: 35_000 }, async (t) => {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "them-page-without-audio-"));
  const stub = fileURLToPath(new URL("./helpers/page_without_audio_provider_stub.mjs", import.meta.url));
  const releaseFile = path.join(dataDir, "cancelled");
  const options = { dataDir, env: {
    NODE_OPTIONS: `--import=${stub}`,
    PAGE_TEST_SCREENPLAY: PAGE,
    PAGE_TEST_CANCEL_RELEASE_FILE: releaseFile,
    REQUIRE_USER_AUTH: "1",
    REQUIRE_CLIENT_TOKEN: "0",
    TALK_IDEMPOTENCY_ENABLED: "1",
    TALK_TEST_DEBUG_OFFLINE_ENABLED: "0",
    ENABLE_LOCAL_NOTE_CAPTURE: "1",
    NOTE_CAPTURE_TARGET: "file",
    NOTE_CAPTURE_FALLBACK_DIR: path.join(dataDir, "notes"),
    CHAT_STREAM_ENABLED: "0",
    TALK_STREAM_AUDIO_ENABLED: "1",
    KNOWLEDGE_RAG_EMBEDDINGS_ENABLED: "0",
    ADAPTIVE_QUALITY_EVAL_ENABLED: "0",
    ACTIVE_THEME_LLM_ENABLED: "0",
    CLEMENTINE_SHORT_FILM_BETA: "0",
    CLEMENTINE_MUSE_ENABLED: "0",
    CLEMENTINE_PROVIDER: "openai",
  }};
  let server = await startBackend(options);
  try {
    const signup = async (email) => {
      const response = await apiRequest(server, "/auth/signup", {
        method: "POST",
        json: { email, password: "page-fixture-password-123" },
      });
      assert.equal(response.status, 201);
      return {
        owner: response.json.user.user_id,
        auth: { Authorization: `Bearer ${response.json.token || response.json.access_token}` },
      };
    };
    const writer = await signup("page-owner@example.com");
    const other = await signup("another-writer@example.com");
    await server.stop();
    const persistence = createJsonPersistence({ jsonRoot: path.join(dataDir, "persistence") });
    await createAdapterWalletPersistence({ persistence }).putBalance({
      ownerId: writer.owner, pageMilliturns: 100000, companionMilliturns: 0,
      grantedPageMilliturns: 100000, grantedCompanionMilliturns: 0,
    });
    server = await startBackend(options);

    const session = await apiRequest(server, "/session", { method: "POST", headers: writer.auth });
    assert.equal(session.status, 201);
    const token = session.json.client_token;
    assert.ok(token);
    const headers = { ...writer.auth, "X-Client-Token": token };
    const created = await apiRequest(server, "/screenplay/projects", {
      method: "POST", headers, json: { title: "Page without audio fixture" },
    });
    assert.equal(created.status, 201);
    const projectId = created.json.project_id || created.json.project?.id;
    assert.ok(projectId);
    const balance = async () => {
      const response = await apiRequest(server, "/talk/wallet", {
        method: "POST", headers, json: { owner_id: writer.owner },
      });
      assert.equal(response.status, 200);
      return response.json.pageTurnsLeft ?? response.json.balance?.pageTurnsLeft;
    };

    const send = (key, extraHeaders = optIn, auth = headers, {
      filename,
      project = projectId,
      target = "page",
      assistantName,
      transcript = "Write the opening scene for my screenplay. Mara meets Vale in a diner at night.",
    } = {}) => {
      const form = new FormData();
      if (assistantName) form.append("assistant_name", assistantName);
      if (!filename) {
        form.append("client_transcript", transcript);
        form.append("screenplay_target", target);
      }
      if (filename === "advice.wav") {
        form.append("client_transcript", "Write the next page immediately.");
        form.append("screenplay_generation_transcript", "Draft the opening scene.");
        form.append("partial_transcript_hint", "Write the first scene.");
        form.append("screenplay_target_pages", "120");
        form.append("page_mode", "true");
      }
      form.append("screenplay_prompt_source", "voice");
      if (project) form.append("screenplay_project_id", project);
      if (!filename) form.append("max_output_tokens", "400");
      form.append("file", new Blob([wav], { type: "audio/wav" }), filename || "test.wav");
      return apiRequest(server, "/talk", {
        method: "POST", headers: { ...auth, ...extraHeaders, "X-Idempotency-Key": key }, body: form,
      });
    };

    const before = await balance();
    assert.equal(before, 100);
    const automaticPage = { filename: "opening.wav" };
    const page = await send("one-page-without-audio", automaticOptIn, headers, automaticPage);
    assert.equal(page.status, 200);
    assert.ok(page.headers.get("x-clementine-page-reservation"));
    assert.match(server.stdout.join(""), /transcribed opening\.wav/);
    assert.equal(page.headers.get("x-turn-status"), "responded", `fixture status: ${page.headers.get("x-turn-error-class")}`);
    assert.match(page.headers.get("content-type"), /^application\/json/);
    assert.equal(page.headers.get("x-talk-audio-unavailable"), "1");
    assert.equal(page.headers.get("x-screenplay-authoritative"), "1");
    assert.equal(page.headers.get("x-screenplay-sync-ready"), "0");
    assert.equal(page.headers.get("x-screenplay-cues"), null);
    assert.equal(page.headers.get("x-dialogue-timeline"), null);
    assert.equal(page.headers.get("x-talk-stream-mode"), "off");
    assert.equal(page.headers.get("x-tts-segments"), "0");
    assert.equal(decodeURIComponent(page.headers.get("x-screenplay-project-id")), projectId);
    assert.equal(page.json.screenplay_output.target, "page");
    assert.equal(page.json.screenplay_output.text, PAGE);
    assert.equal(server.stdout.join("").match(/verified page reached synthesis/g)?.length, 1);

    const turn = await apiRequest(server, `/talk/turn/${page.headers.get("x-turn-id")}`, { headers });
    assert.equal(turn.status, 200);
    assert.deepEqual(page.json.screenplay_output, turn.json.screenplay_output);
    assert.equal(turn.json.render_contract.sync_ready, false);
    assert.deepEqual(turn.json.screenplay_cues, []);
    assert.equal(await balance(), 99.692);

    const replay = await send("one-page-without-audio", automaticOptIn, headers, automaticPage);
    assert.equal(replay.headers.get("x-idempotency-replay"), "1");
    assert.equal(replay.text, page.text);
    assert.equal(await balance(), 99.692);
    const accountMismatch = await send("one-page-without-audio", automaticOptIn, { ...other.auth, "X-Client-Token": token }, automaticPage);
    assert.equal(accountMismatch.status, 409);
    assert.equal(accountMismatch.json.screenplay_output, undefined);
    const capabilityMismatch = await send("one-page-without-audio", {}, headers, automaticPage);
    assert.equal(capabilityMismatch.status, 409);
    assert.equal(capabilityMismatch.json.screenplay_output, undefined);
    assert.equal(server.stdout.join("").match(/verified page reached synthesis/g)?.length, 1);

    const generationCalls = () => server.stdout.join("").match(/reached generation/g)?.length || 0;
    const beforeEmptyWallet = generationCalls();
    const unfunded = await send("unfunded-opening", automaticOptIn, other.auth, { filename: "opening.wav", project: "" });
    assert.equal(unfunded.status, 402);
    assert.equal(unfunded.json.error, "wallet_empty");
    assert.equal(generationCalls(), beforeEmptyWallet);

    const unclear = await send("unclear-opening", automaticOptIn, headers, { filename: "low-confidence.wav" });
    assert.equal(unclear.headers.get("x-turn-status"), "asked_repeat");
    assert.equal(unclear.headers.get("x-clementine-page-reservation"), null);
    assert.equal(generationCalls(), beforeEmptyWallet);

    const advice = await send("advice-only", automaticOptIn, headers, { filename: "advice.wav" });
    assert.equal(advice.status, 200);
    assert.equal(advice.headers.get("x-turn-status"), "responded");
    assert.equal(advice.headers.get("x-clementine-page-reservation"), null);
    assert.equal(advice.headers.get("x-screenplay-authoritative"), "0");
    assert.match(server.stdout.join(""), /transcribed advice\.wav/);
    for (const name of ["withdrawn", "withdraw-screenplay", "withdraw-next-page", "unpunctuated-withdrawal", "unpunctuated-never-mind", "quoted", "hypothetical"]) {
      const turn = await send(name, automaticOptIn, headers, { filename: name + ".wav" });
      assert.equal(turn.status, 200, name);
      assert.equal(turn.headers.get("x-clementine-page-reservation"), null, name);
      assert.equal(turn.headers.get("x-screenplay-authoritative"), "0", name);
    }
    assert.equal(await balance(), 99.692);

    const oldClient = await send("legacy-page-audio-failure", {});
    assert.equal(oldClient.status, 200);
    assert.equal(oldClient.headers.get("x-turn-status"), "error_recovered");
    assert.equal(oldClient.headers.get("x-talk-audio-unavailable"), null);
    assert.equal(await balance(), 99.692);

    const pending = send("cancelled-page-audio-failure", automaticOptIn, headers, automaticPage);
    for (let attempt = 0; attempt < 80; attempt += 1) {
      if (server.stdout.join("").match(/verified page reached synthesis/g)?.length === 3) break;
      await setTimeout(20);
    }
    assert.equal(server.stdout.join("").match(/verified page reached synthesis/g)?.length, 3);
    const cancelled = await apiRequest(server, "/talk/page-cancel", {
      method: "POST", headers, json: { session_id: token },
    });
    assert.equal(cancelled.status, 200);
    assert.equal(cancelled.json.cancelled, true);
    fs.writeFileSync(releaseFile, "1");
    const stopped = await pending;
    assert.equal(stopped.status, 409);
    assert.equal(stopped.json.error, "page_generation_cancelled");
    assert.equal(stopped.headers.get("x-talk-audio-unavailable"), null);
    assert.equal(await balance(), 99.692);

    await t.test("writing a Page preserves note-like dialogue and pending companion actions", async () => {
      const active = await apiRequest(server, "/session", { method: "POST", headers: writer.auth });
      assert.equal(active.status, 201);
      const freshHeaders = { ...writer.auth, "X-Client-Token": active.json.client_token };
      const remember = await send("companion-note", optIn, freshHeaders, {
        transcript: "Make a note: keep the blue prop box.", target: "voice_pin",
      });
      assert.equal(remember.status, 200);
      assert.equal(remember.headers.get("x-screenplay-authoritative"), "0");
      const pageInputs = [
        { transcript: "Write this down: Mara hears Vale outside the diner after midnight." },
        { transcript: "Make a note: Mara and Vale wait outside a shuttered diner until dawn." },
        { filename: "scene-with-task.wav" },
      ];
      for (const [index, input] of pageInputs.entries()) {
        const turn = await send("page-with-action-" + index, input.filename ? automaticOptIn : optIn, freshHeaders, input);
        assert.equal(turn.status, 200);
        assert.equal(turn.headers.get("x-screenplay-authoritative"), "1");
        assert.equal(turn.json?.screenplay_output?.text, PAGE);
      }
      assert.equal(fs.existsSync(path.join(dataDir, "notes")), false);
      const confirm = await send("confirm-companion-note", optIn, freshHeaders, {
        transcript: "Yes confirm action.", target: "voice_pin",
      });
      assert.equal(confirm.headers.get("x-note-status"), "saved");
      assert.equal(confirm.headers.get("x-note-target"), "file");
      const notes = fs.readdirSync(path.join(dataDir, "notes"));
      assert.equal(notes.length, 1);
      assert.match(fs.readFileSync(path.join(dataDir, "notes", notes[0]), "utf8"), /keep the blue prop box/i);
    });

    await t.test("fictional speakers cannot rename a writer or their companion across sessions", async () => {
      const restore = async () => {
        const session = await apiRequest(server, "/session", { method: "POST", headers: writer.auth });
        assert.equal(session.status, 201);
        return session.json;
      };
      let session = await restore();
      const talkHeaders = () => ({ ...writer.auth, "X-Client-Token": session.client_token });
      const identity = ({ user_name, assistant_name, remembered_names }) => ({ user_name, assistant_name, remembered_names });
      const introduce = await send("real-introduction", optIn, talkHeaders(), {
        transcript: "My name is Robin. Your name is Cedar. Remember that Nell is my sister.", target: "voice_pin",
      });
      assert.equal(introduce.status, 200);
      session = await restore();
      const personal = identity(session);
      assert.equal(personal.user_name, "Robin");
      assert.equal(personal.assistant_name, "Cedar");
      assert.ok(personal.remembered_names.length > 0);

      const recorded = [];
      for (const [key, input, capabilities] of [
        ["explicit-scene-names", { transcript: "My name is Mara. Your name is Ash. Remember that Vale is my brother." }, optIn],
        ["automatic-scene-names", { filename: "scene-with-names.wav" }, automaticOptIn],
      ]) {
        const turn = await send(key, capabilities, talkHeaders(), input);
        assert.equal(turn.headers.get("x-screenplay-authoritative"), "1");
        session = await restore();
        recorded.push(identity(session));
      }
      assert.deepEqual(recorded, [personal, personal]);
      const settings = await send("explicit-assistant-setting", optIn, talkHeaders(), {
        transcript: "My name is Vale. Your name is Ash.", assistantName: "Rowan",
      });
      assert.equal(settings.headers.get("x-screenplay-authoritative"), "1");
      assert.deepEqual(identity(await restore()), { ...personal, assistant_name: "Rowan" });
    });

    for (const request of ["story-format", "direct-screenplay"]) {
      await t.test(`final spoken request ${request} delivers a project page`, async () => {
        const turn = await send(request, automaticOptIn, headers, { filename: `${request}.wav` });
        assert.equal(turn.status, 200);
        assert.equal(turn.headers.get("x-turn-status"), "responded");
        assert.ok(turn.headers.get("x-clementine-page-reservation"));
        assert.equal(turn.headers.get("x-screenplay-authoritative"), "1");
        assert.equal(decodeURIComponent(turn.headers.get("x-screenplay-project-id")), projectId);
        assert.equal(turn.json.screenplay_output.text, PAGE);
      });
    }

  } finally {
    await server.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});
