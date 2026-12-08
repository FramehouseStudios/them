import assert from "node:assert/strict";
import { readFileSync, rmSync } from "node:fs";
import test from "node:test";
import { apiRequest, startBackend } from "./helpers/backend_test_server.mjs";

test("Talk preserves writer responses while keeping content and client keys out of service logs", async (t) => {
  const transcript = "My name is Larkspur. The night ferry keeps a silver ledger.";
  const reply = "Leave the violet receipt inside the night ferry’s silver ledger, Larkspur.";
  const assistant = "Marigold";
  const speculativeKey = "private-ferry-preview";
  const promptHash = "ac542e385d71eac4";
  const replayKey = "private-ferry-receipt";
  const stub = new URL("./helpers/talk_privacy_provider_stub.mjs", import.meta.url);
  const server = await startBackend({
    unsetEnv: ["DATABASE_URL", "REDIS_URL"],
    env: {
      NODE_OPTIONS: "--import=" + stub.href,
      TALK_PRIVACY_TRANSCRIPT: transcript,
      TALK_PRIVACY_REPLY: reply,
      OPENAI_API_KEY: "test-openai-key",
      CLEMENTINE_PROVIDER: "openai",
      INTERACTIVE_TTS_PROVIDER: "openai",
      TALK_TEST_DEBUG_TRANSCRIPT_ENABLED: "0",
      TALK_TEST_DEBUG_OFFLINE_ENABLED: "0",
      CHAT_STREAM_ENABLED: "0",
      TALK_STREAM_AUDIO_ENABLED: "0",
      CLEMENTINE_MUSE_ENABLED: "0",
      KNOWLEDGE_RAG_EMBEDDINGS_ENABLED: "0",
      ADAPTIVE_QUALITY_EVAL_ENABLED: "0",
    },
  });
  t.after(async () => {
    if (server.child.exitCode === null && server.child.signalCode === null) await server.stop();
    rmSync(server.dataDir, { recursive: true, force: true });
  });
  const signup = await apiRequest(server, "/auth/signup", {
    method: "POST", json: { email: "fixture@example.test", password: "fixture-password-97" },
  });
  assert.equal(signup.status, 201);
  const headers = { Authorization: "Bearer " + signup.json.access_token };
  const session = await apiRequest(server, "/session", { method: "POST", headers, json: {} });
  assert.equal(session.status, 201);
  const client = session.json.client_token;
  headers["X-Client-Token"] = client;

  const wav = new Blob([readFileSync(new URL("../test.wav", import.meta.url))], { type: "audio/wav" });
  async function talk(fields = {}, extraHeaders = {}) {
    const body = new FormData();
    body.set("file", wav, "turn.wav");
    body.set("assistant_name", assistant);
    for (const [name, value] of Object.entries(fields)) body.set(name, value);
    return fetch(server.baseUrl + "/talk", { method: "POST", body, headers: {
      ...headers, "X-APP-TOKEN": server.env.APP_TOKEN, ...extraHeaders,
    } });
  }

  const normal = await talk({}, { "Idempotency-Key": replayKey });
  assert.equal(normal.status, 200);
  assert.equal(normal.headers.get("x-turn-status"), "responded");
  assert.equal(normal.headers.get("x-assistant-self-name"), assistant);
  const normalAudio = Buffer.from(await normal.arrayBuffer());
  assert.equal(normalAudio.subarray(0, 3).toString(), "ID3");
  const stored = await apiRequest(server, "/talk/turn/" + normal.headers.get("x-turn-id"), { headers });
  assert.equal(stored.status, 200);
  assert.equal(stored.json.transcript, transcript);
  assert.ok(stored.json.reply.length > 10);
  const replay = await talk({}, { "Idempotency-Key": replayKey });
  assert.equal(replay.headers.get("x-idempotency-replay"), "1");
  assert.equal(replay.headers.get("x-turn-id"), normal.headers.get("x-turn-id"));
  assert.deepEqual(Buffer.from(await replay.arrayBuffer()), normalAudio);

  const previewTranscript = "The ferry lantern hung above the ticket desk while the passengers waited quietly along the railing.";
  const prepared = await talk({ client_transcript: previewTranscript, speculative_mode: "prepare", speculative_key: speculativeKey,
    speculative_prompt_hash: promptHash }, { "X-Speculative-Mode": "prepare" });
  assert.equal(prepared.status, 201);
  const metadata = await prepared.json();
  assert.equal(metadata.speculative_key, speculativeKey);
  assert.equal(metadata.prompt_hash, promptHash);
  const reuseFields = { client_transcript: previewTranscript, speculative_reuse_key: speculativeKey, speculative_prompt_hash: promptHash };
  const hit = await talk(reuseFields);
  assert.equal(hit.status, 200);
  assert.equal(hit.headers.get("x-speculative-reuse"), "1");
  assert.equal(hit.headers.get("x-speculative-key"), speculativeKey);
  assert.equal(hit.headers.get("x-speculative-prompt-hash"), promptHash);
  await hit.arrayBuffer();
  const hitTurn = await apiRequest(server, "/talk/turn/" + hit.headers.get("x-turn-id"), { headers });
  assert.equal(hitTurn.status, 200);
  assert.ok(hitTurn.json.reply.includes("violet receipt"));
  const miss = await talk({ ...reuseFields, speculative_reuse_key: "another-fixture-key" });
  assert.equal(miss.status, 200);
  assert.equal(miss.headers.get("x-speculative-reuse"), "0");
  await miss.arrayBuffer();

  await server.stop();
  const logs = server.stdout.join("") + server.stderr.join("");
  const privateFields = { transcript: "silver ledger", reply: "violet receipt", writerName: "Larkspur",
    assistantName: assistant, clientToken: client, speculativeKey, unusedSpeculativeKey: "another-fixture-key",
    promptHash, replayKey };
  const exposed = Object.entries(privateFields).filter(([, value]) => logs.includes(value)).map(([name]) => name);
  assert.deepEqual(exposed, [], "Private fields appeared in service logs");
  for (const marker of ["transcription model=", "assistant reply chars=", "talk_idempotency replay=1",
    "assistant_self_name updated", "user_identity_update", "speculative_prepare stored=1",
    "speculative_reuse requested=1 hit=1", "speculative_reuse requested=1 hit=0"]) {
    assert.ok(logs.includes(marker), "Missing diagnostic: " + marker);
  }
});
