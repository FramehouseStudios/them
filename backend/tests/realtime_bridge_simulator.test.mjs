import assert from "node:assert/strict";
import { test } from "node:test";

import { RealtimeBridgeRuntimeSimulator } from "./helpers/realtime_bridge_simulator.mjs";

process.env.RUN_SERVER = "0";
process.env.OUTBOX_SNAPSHOT_ENABLED = "0";
process.env.OPENAI_API_KEY ||= "test-openai-key";
process.env.REALTIME_PROVIDER ||= "stub";

const { renderRealtimeBridgeHtml } = await import("../index.js");

function createSimulator() {
  return new RealtimeBridgeRuntimeSimulator(renderRealtimeBridgeHtml());
}

test("[realtime-simulator] reports first text and audio once on a deterministic clock", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.roundTripSeconds = 0.42;
  await simulator.runScheduledIntervals();
  simulator.advance(100);
  simulator.providerEvent({ type: "response.created" });
  simulator.advance(320);
  simulator.providerEvent({ type: "response.output_text.delta", delta: "The door" });
  simulator.providerEvent({ type: "response.output_text.delta", delta: " opens." });
  simulator.advance(280);
  simulator.providerEvent({ type: "output_audio_buffer.started" });
  simulator.providerEvent({ type: "output_audio_buffer.started" });
  simulator.providerEvent({ type: "response.output_text.done", text: "The door opens." });

  assert.equal(simulator.eventsOfType("connected").length, 1);
  assert.equal(simulator.eventsOfType("network_profile").at(-1).networkClass, "constrained");
  assert.equal(simulator.eventsOfType("latency_first_text").length, 1);
  assert.equal(simulator.eventsOfType("latency_first_text")[0].elapsedMs, 420);
  assert.equal(simulator.eventsOfType("latency_first_audio").length, 1);
  assert.equal(simulator.eventsOfType("latency_first_audio")[0].elapsedMs, 700);
  assert.equal(simulator.eventsOfType("assistant_speaking").length, 1);
  assert.equal(simulator.eventsOfType("assistant_text_final")[0].text, "The door opens.");
});

test("[realtime-simulator] interruption races clear audio and preserve response ordinals", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.providerEvent({ type: "response.created" });
  simulator.providerEvent({
    type: "response.output_item.added",
    item: { id: "assistant-item-1", role: "assistant" },
  });
  simulator.providerEvent({ type: "output_audio_buffer.started" });
  simulator.advance(45);
  simulator.providerEvent({ type: "input_audio_buffer.speech_started" });

  const sentTypes = simulator.currentDataChannel.sent.map((event) => event.type);
  assert.deepEqual(sentTypes, [
    "output_audio_buffer.clear",
    "response.cancel",
    "conversation.item.truncate",
  ]);
  assert.equal(simulator.eventsOfType("latency_barge_in_started").length, 1);

  simulator.advance(80);
  simulator.providerEvent({
    type: "error",
    error: { code: "response_cancel_not_active", message: "No active response." },
  });
  simulator.providerEvent({ type: "response.output_text.done", text: "stale output" });

  const interruption = simulator.eventsOfType("assistant_interrupted")[0];
  assert.equal(simulator.eventsOfType("latency_barge_in_ack")[0].elapsedMs, 80);
  assert.equal(interruption.responseOrdinal, 1);
  assert.equal(simulator.eventsOfType("assistant_text_final").at(-1).responseOrdinal, 1);
});

test("[realtime-simulator] a disconnected bridge can start a fresh session", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const firstPeer = simulator.currentPeerConnection;
  simulator.setConnectionState("failed");
  simulator.stop();

  await simulator.start();
  const secondPeer = simulator.currentPeerConnection;
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.providerEvent({ type: "response.created" });

  assert.notEqual(firstPeer, secondPeer);
  assert.equal(simulator.eventsOfType("connecting").length, 2);
  assert.equal(simulator.eventsOfType("connected").length, 2);
  assert.equal(simulator.eventsOfType("transport_lost").length, 1);
  assert.ok(simulator.eventsOfType("disconnected").length >= 1);
  assert.equal(simulator.eventsOfType("assistant_thinking").at(-1).responseOrdinal, 1);
  assert.equal(simulator.eventsOfType("error").length, 0);
});

test("[realtime-simulator] connected waits until the event channel is writable", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.currentDataChannel.readyState = "connecting";

  simulator.setConnectionState("connected");
  assert.equal(simulator.eventsOfType("connected").length, 0);

  simulator.currentDataChannel.readyState = "open";
  simulator.currentDataChannel.emit("open");
  simulator.currentDataChannel.emit("open");

  assert.equal(simulator.eventsOfType("connected").length, 1);
});

test("[realtime-simulator] transport loss preserves a final mid-turn transcript once", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_started" });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.delta",
    delta: "Move Mara into ",
  });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.delta",
    delta: "Act Two.",
  });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.completed",
    transcript: "Move Mara into Act Two.",
  });
  simulator.providerEvent({ type: "response.created" });

  simulator.setConnectionState("failed");

  const losses = simulator.eventsOfType("transport_lost");
  assert.equal(losses.length, 1);
  assert.equal(losses[0].cause, "peer_connection_failed");
  assert.equal(losses[0].userTranscript, "Move Mara into Act Two.");
  assert.equal(losses[0].transcriptIsFinal, true);
  assert.equal(losses[0].assistantResponseActive, true);
  assert.equal(losses[0].assistantSpeaking, false);
  assert.equal(losses[0].recoverable, true);
  assert.equal(losses[0].credentialRefreshRecommended, true);
});

test("[realtime-simulator] playback loss reports speaking state for stage-aware repair", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.completed",
    transcript: "Finish the ferry scene.",
  });
  simulator.providerEvent({ type: "response.created" });
  simulator.providerEvent({ type: "output_audio_buffer.started" });

  simulator.setConnectionState("disconnected");

  const loss = simulator.eventsOfType("transport_lost")[0];
  assert.equal(loss.userTranscript, "Finish the ferry scene.");
  assert.equal(loss.transcriptIsFinal, true);
  assert.equal(loss.assistantResponseActive, true);
  assert.equal(loss.assistantSpeaking, true);
});

test("[realtime-simulator] a fresh session can resume an interrupted text turn", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");

  assert.equal(simulator.resumeTurn("Move Mara into Act Two.", "recovered-turn-1"), true);

  assert.deepEqual(
    simulator.currentDataChannel.sent.map((event) => event.type),
    ["conversation.item.create", "response.create"]
  );
  assert.equal(
    simulator.currentDataChannel.sent[0].item.content[0].text,
    "Move Mara into Act Two."
  );
  assert.equal(simulator.eventsOfType("turn_repair_submitted").length, 1);
  assert.equal(simulator.eventsOfType("turn_repair_submitted")[0].turnID, "recovered-turn-1");
});

test("[realtime-simulator] updates project grounding without reconnecting", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const peer = simulator.currentPeerConnection;

  assert.equal(
    simulator.updateInstructions(
      "Mara now returns for both sisters. Never repeat the resolved question.",
      "memory-v12|screenplay_question_resolved|split-ferries"
    ),
    true
  );
  assert.equal(simulator.currentPeerConnection, peer);
  assert.deepEqual(simulator.currentDataChannel.sent.at(-1), {
    event_id: simulator.currentDataChannel.sent.at(-1).event_id,
    type: "session.update",
    session: {
      type: "realtime",
      instructions: "Mara now returns for both sisters. Never repeat the resolved question.",
    },
  });
  assert.equal(
    simulator.eventsOfType("project_grounding_update_submitted")[0].revision,
    "memory-v12|screenplay_question_resolved|split-ferries"
  );

  simulator.providerEvent({
    type: "session.updated",
    session: {
      type: "realtime",
      instructions: "Mara now returns for both sisters. Never repeat the resolved question.",
    },
  });

  assert.equal(simulator.currentPeerConnection, peer);
  assert.equal(
    simulator.eventsOfType("project_grounding_updated")[0].revision,
    "memory-v12|screenplay_question_resolved|split-ferries"
  );
  assert.equal(simulator.eventsOfType("transport_lost").length, 0);
});

test("[realtime-simulator] retries a missing grounding acknowledgement and records latency", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");

  assert.equal(
    simulator.updateInstructions(
      "Mara returns for both sisters.",
      "memory-v13|canon_correction|split-ferries"
    ),
    true
  );
  assert.equal(
    simulator.currentDataChannel.sent.filter((event) => event.type === "session.update").length,
    1
  );

  assert.equal(await simulator.runNextTimeout(), true);

  const sessionUpdates = simulator.currentDataChannel.sent.filter(
    (event) => event.type === "session.update"
  );
  assert.equal(sessionUpdates.length, 2);
  assert.notEqual(sessionUpdates[0].event_id, sessionUpdates[1].event_id);
  assert.equal(simulator.eventsOfType("project_grounding_update_retrying").length, 1);
  assert.equal(
    simulator.eventsOfType("project_grounding_update_retrying")[0].attempt,
    2
  );

  simulator.advance(280);
  simulator.providerEvent({
    type: "session.updated",
    session: { type: "realtime", instructions: "Mara returns for both sisters." },
  });

  const applied = simulator.eventsOfType("project_grounding_updated")[0];
  assert.equal(applied.revision, "memory-v13|canon_correction|split-ferries");
  assert.equal(applied.attempt, 2);
  assert.equal(applied.elapsedMs, 2_480);
  assert.equal(simulator.eventsOfType("project_grounding_update_failed").length, 0);
});

test("[realtime-simulator] gates the next response until the newest queued grounding is acknowledged", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");

  assert.equal(
    simulator.updateInstructions("Mara returns for Eli.", "memory-v14|learned|split-ferries"),
    true
  );
  assert.equal(
    simulator.updateInstructions(
      "Correction: Mara returns for both Eli and June.",
      "memory-v15|correction|split-ferries"
    ),
    true
  );
  assert.equal(simulator.eventsOfType("project_grounding_update_queued").length, 1);

  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.completed",
    transcript: "What happens when Mara reaches the ferry?",
  });
  simulator.providerEvent({ type: "response.created" });

  assert.equal(simulator.eventsOfType("assistant_thinking").length, 0);
  assert.equal(simulator.eventsOfType("project_grounding_response_deferred").length, 1);
  assert.equal(simulator.currentDataChannel.sent.at(-1).type, "response.cancel");
  simulator.providerEvent({
    type: "response.output_text.done",
    text: "Stale canon should never render.",
  });
  simulator.providerEvent({
    type: "response.output_audio_transcript.done",
    transcript: "Stale canon should never speak.",
  });
  simulator.providerEvent({ type: "output_audio_buffer.started" });
  simulator.providerEvent({
    type: "conversation.item.done",
    item: {
      role: "assistant",
      content: [{ type: "text", text: "Stale fallback output." }],
    },
  });
  assert.equal(simulator.eventsOfType("assistant_text_final").length, 0);
  assert.equal(simulator.eventsOfType("assistant_transcript_final").length, 0);
  assert.equal(simulator.eventsOfType("assistant_speaking").length, 0);
  assert.equal(simulator.currentDataChannel.sent.at(-1).type, "output_audio_buffer.clear");

  simulator.providerEvent({
    type: "session.updated",
    session: { type: "realtime", instructions: "Mara returns for Eli." },
  });
  assert.equal(
    simulator.currentDataChannel.sent.filter((event) => event.type === "session.update").length,
    2
  );
  simulator.providerEvent({
    type: "session.updated",
    session: { type: "realtime", instructions: "Mara returns for Eli." },
  });
  assert.equal(simulator.eventsOfType("project_grounding_update_ack_ignored").length, 1);
  assert.equal(simulator.eventsOfType("project_grounding_updated").length, 1);
  simulator.providerEvent({
    type: "response.done",
    response: { status: "cancelled", output: [] },
  });
  assert.equal(
    simulator.currentDataChannel.sent.filter((event) => event.type === "response.create").length,
    0
  );

  simulator.providerEvent({
    type: "session.updated",
    session: {
      type: "realtime",
      instructions: "Correction: Mara returns for both Eli and June.",
    },
  });

  assert.equal(
    simulator.currentDataChannel.sent.filter((event) => event.type === "response.create").length,
    1
  );
  assert.equal(simulator.eventsOfType("project_grounding_response_resumed").length, 1);
  assert.equal(
    simulator.eventsOfType("project_grounding_response_resumed")[0].revision,
    "memory-v15|correction|split-ferries"
  );

  simulator.providerEvent({ type: "response.created" });
  assert.equal(simulator.eventsOfType("assistant_thinking").length, 1);
  assert.equal(simulator.eventsOfType("transport_lost").length, 0);
});

test("[realtime-simulator] exhausted grounding retries repair instead of releasing stale output", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");

  simulator.updateInstructions(
    "Mara returns for both Eli and June.",
    "memory-v16|correction|split-ferries"
  );
  simulator.providerEvent({ type: "input_audio_buffer.speech_stopped" });
  simulator.providerEvent({
    type: "conversation.item.input_audio_transcription.completed",
    transcript: "Continue from Mara reaching the ferry.",
  });
  simulator.providerEvent({ type: "response.created" });

  assert.equal(await simulator.runNextTimeout(), true);
  assert.equal(await simulator.runNextTimeout(), true);
  assert.equal(await simulator.runNextTimeout(), true);

  const failure = simulator.eventsOfType("project_grounding_update_failed")[0];
  assert.equal(failure.revision, "memory-v16|correction|split-ferries");
  assert.equal(failure.attempt, 3);
  assert.equal(failure.reason, "ack_timeout");
  assert.equal(failure.responseDeferred, true);
  assert.equal(simulator.eventsOfType("project_grounding_update_retrying").length, 2);
  assert.equal(
    simulator.currentDataChannel.sent.filter((event) => event.type === "response.create").length,
    0
  );
  assert.equal(simulator.eventsOfType("assistant_thinking").length, 0);

  const loss = simulator.eventsOfType("transport_lost")[0];
  assert.equal(loss.cause, "project_grounding_update_failed");
  assert.equal(loss.userTranscript, "Continue from Mara reaching the ferry.");
  assert.equal(loss.transcriptIsFinal, true);
  assert.equal(loss.assistantResponseActive, true);
});

test("[realtime-simulator] intentional stop never emits a transport loss", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");

  simulator.stop();

  assert.equal(simulator.eventsOfType("transport_lost").length, 0);
  assert.equal(simulator.eventsOfType("disconnected").length, 1);
  assert.equal(simulator.eventsOfType("disconnected")[0].intentional, true);
});

for (const earlyReply of [true, false]) {
  test("[realtime-simulator] overlapping speech keeps the latest input " +
    (earlyReply ? "after an early reply" : "before its reply"), async () => {
    const simulator = createSimulator();
    await simulator.start();
    simulator.setConnectionState("connected");
    const send = (type, fields) => simulator.providerEvent({ type, ...fields });
    for (const item_id of ["a", "b"]) {
      send("input_audio_buffer.speech_started", { item_id });
      send("input_audio_buffer.speech_stopped", { item_id });
      send("input_audio_buffer.committed", { item_id });
    }
    send("response.created", { response: { id: "reply-b" } });
    const reply = () => send("response.output_text.done", { response_id: "reply-b", text: "Answer B" });
    if (earlyReply) reply();
    send("conversation.item.input_audio_transcription.delta", { item_id: "a", delta: "Late A" });
    send("conversation.item.input_audio_transcription.completed", { item_id: "a", transcript: "Question A" });
    send("conversation.item.input_audio_transcription.delta", { item_id: "b", delta: "Question B" });
    send("conversation.item.input_audio_transcription.completed", { item_id: "b", transcript: "Question B" });
    if (!earlyReply) reply();
    send("conversation.item.input_audio_transcription.completed", { item_id: "a", transcript: "Duplicate A" });

    assert.deepEqual(simulator.eventsOfType("user_transcript_final").map(e => e.text), ["Question B"]);
    assert.deepEqual(simulator.eventsOfType("user_transcript_partial").map(e => e.text), ["Question B"]);
    assert.deepEqual(simulator.eventsOfType("assistant_text_final").map(e => e.text), ["Answer B"]);
    simulator.setConnectionState("failed");
    assert.equal(simulator.eventsOfType("transport_lost")[0].userTranscript, "Question B");
  });
}

test("[realtime-simulator] late output cannot inherit the next response ordinal", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const send = (type, fields) => simulator.providerEvent({ type, ...fields });
  for (const item_id of ["a", "b"]) {
    send("input_audio_buffer.speech_started", { item_id });
    send("input_audio_buffer.committed", { item_id });
    send("response.created", { response: { id: "reply-" + item_id } });
    send("response.output_item.added", {
      response_id: "reply-" + item_id, item: { id: "output-" + item_id, role: "assistant" },
    });
  }
  const stale = { role: "assistant", id: "output-a", content: [{ type: "output_text", text: "Stale" }] };
  send("response.output_text.done", { response_id: "reply-a", text: "Stale" });
  send("conversation.item.done", { item: stale });
  send("response.done", { response: { id: "reply-a", output: [stale] } });
  send("response.output_text.done", { response_id: "reply-b", text: "Answer B" });
  assert.deepEqual(simulator.eventsOfType("assistant_text_final").map(e => e.text), ["Answer B"]);
  assert.equal(simulator.eventsOfType("assistant_text_final")[0].responseOrdinal, 2);
});

test("[realtime-simulator] interruption and reconnect retire the previous input and response", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const send = (type, fields) => simulator.providerEvent({ type, ...fields });
  send("input_audio_buffer.speech_started", { item_id: "a" });
  send("input_audio_buffer.committed", { item_id: "a" });
  send("response.created", { response: { id: "reply-a" } });
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("response.output_text.done", { response_id: "reply-a", text: "Interrupted" });
  send("input_audio_buffer.committed", { item_id: "b" });
  send("conversation.item.input_audio_transcription.completed", { transcript: "Unidentified" });
  send("conversation.item.input_audio_transcription.completed", { item_id: "b", transcript: "New" });
  send("conversation.item.input_audio_transcription.completed", { item_id: "b", transcript: "Duplicate" });
  send("response.created", { response: { id: "reply-b" } });
  send("response.output_text.done", { text: "Unidentified" });
  assert.deepEqual(simulator.eventsOfType("user_transcript_final").map(e => e.text), ["New"]);
  assert.equal(simulator.eventsOfType("assistant_text_final").length, 0);
  simulator.stop();
  await simulator.start();
  simulator.setConnectionState("connected");
  send("input_audio_buffer.speech_started");
  send("conversation.item.input_audio_transcription.completed", { transcript: "Restart" });
  send("response.created");
  send("response.output_text.done", { text: "Fresh" });
  assert.equal(simulator.eventsOfType("user_transcript_final").at(-1).text, "Restart");
  assert.equal(simulator.eventsOfType("assistant_text_final").at(-1).text, "Fresh");
});

for (const late of [true, false]) {
  test("[realtime-simulator] the next interruption survives " +
    (late ? "late" : "prompt") + " cancellation acknowledgements", async () => {
    const simulator = createSimulator();
    await simulator.start();
    simulator.setConnectionState("connected");
    const send = (type, fields) => simulator.providerEvent({ type, ...fields });
    const speak = item_id => {
      simulator.advance(50);
      send("input_audio_buffer.speech_started", { item_id });
      send("input_audio_buffer.committed", { item_id });
    };
    const respond = response_id => {
      send("response.created", { response: { id: response_id } });
      send("response.output_item.added", { response_id, item: { id: response_id, role: "assistant" } });
      send("output_audio_buffer.started", { response_id });
    };
    const acknowledge = () => {
      send("response.done", { response: { id: "first", status: "cancelled" } });
      send("output_audio_buffer.cleared", { response_id: "first" });
    };
    speak("a");
    respond("first");
    speak("b");
    if (!late) acknowledge();
    respond("second");
    if (late) acknowledge();
    send("response.output_text.done", { response_id: "first", text: "Stale" });
    send("response.output_text.done", { response_id: "second", text: "Current" });
    assert.deepEqual(simulator.eventsOfType("assistant_text_final").map(e => e.text), ["Current"]);
    assert.equal(simulator.eventsOfType("assistant_idle").at(-1).responseOrdinal, 1);
    speak("c");
    acknowledge();
    send("output_audio_buffer.cleared", { response_id: "second" });
    const sent = simulator.currentDataChannel.sent;
    assert.deepEqual(sent.filter(e => e.type === "conversation.item.truncate").map(e => e.item_id), ["first", "second"]);
    assert.equal(sent.filter(e => e.type === "response.cancel").length, 2);
    assert.equal(sent.filter(e => e.type === "output_audio_buffer.clear").length, 2);
    assert.equal(simulator.eventsOfType("latency_barge_in_ack").length, 2);
    // The old acknowledgement is measured but must not flip B's speaking indicator off.
    assert.deepEqual(simulator.eventsOfType("assistant_interrupted").map(e => e.responseOrdinal), late ? [2] : [1, 2]);
  });
}

test("[realtime-simulator] a disconnected channel cannot replace the new input", async () => {
  const simulator = createSimulator();
  await simulator.start();
  const old = simulator.currentDataChannel;
  simulator.stop();
  await simulator.start();
  simulator.setConnectionState("connected");
  simulator.providerEvent({ type: "input_audio_buffer.speech_started", item_id: "new" });
  old.emitProviderEvent({ type: "input_audio_buffer.speech_started", item_id: "old" });
  simulator.providerEvent({ type: "conversation.item.input_audio_transcription.completed", item_id: "new", transcript: "Fresh" });
  assert.deepEqual(simulator.eventsOfType("user_transcript_final").map(e => e.text), ["Fresh"]);
});

// Exercise the actual analyser loop and the WebRTC channel on the same deterministic clock.
async function playingReply() {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const send = (type, fields) => simulator.providerEvent({ type, ...fields });
  const respond = response_id => {
    send("response.created", { response: { id: response_id } });
    send("output_audio_buffer.started", { response_id });
  };
  send("input_audio_buffer.speech_started", { item_id: "a" });
  send("input_audio_buffer.committed", { item_id: "a" });
  respond("first");
  return { simulator, send, respond };
}

for (const firstAck of ["cleared", "cancelled"]) {
  test("[realtime-simulator] sustained speech survives " + firstAck + " arriving first", async () => {
    const { simulator, send, respond } = await playingReply();
    const clear = () => send("output_audio_buffer.cleared", { response_id: "first" });
    const cancel = () => send("response.done", { response: { id: "first", status: "cancelled" } });
    send("input_audio_buffer.speech_started", { item_id: "b" });
    send("conversation.item.input_audio_transcription.delta", { item_id: "b", delta: "Finish " });
    const [early, late] = firstAck === "cleared" ? [clear, cancel] : [cancel, clear];
    early();
    simulator.microphoneFrame(0.2);
    simulator.microphoneFrame(0.2);
    late();
    send("input_audio_buffer.speech_stopped", { item_id: "b" });
    send("input_audio_buffer.committed", { item_id: "b" });
    send("conversation.item.input_audio_transcription.delta", { item_id: "b", delta: "the scene." });
    send("conversation.item.input_audio_transcription.completed", { item_id: "b" });
    respond("second");
    send("response.output_text.done", { response_id: "second", text: "New reply" });
    assert.deepEqual(simulator.eventsOfType("user_transcript_final").map(e => e.text), ["Finish the scene."]);
    assert.deepEqual(simulator.eventsOfType("assistant_text_final").map(e => e.text), ["New reply"]);
    assert.equal(simulator.eventsOfType("user_speech_started").length, 2);
    assert.equal(simulator.currentDataChannel.sent.filter(e => e.type === "response.cancel").length, 1);
    assert.equal(simulator.eventsOfType("latency_barge_in_ack").length, 1);
    assert.equal(simulator.remoteAudio.muted, false);
  });
}

test("[realtime-simulator] a late audio start cannot unmute an interrupted reply", async () => {
  const { simulator, send, respond } = await playingReply();
  simulator.microphoneFrame(0.2);
  simulator.microphoneFrame(0.2);
  assert.equal(simulator.remoteAudio.muted, true);
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("output_audio_buffer.cleared", { response_id: "first" });
  send("output_audio_buffer.started", { response_id: "first" });
  assert.equal(simulator.remoteAudio.muted, true);
  assert.equal(simulator.eventsOfType("assistant_speaking").length, 1);
  send("input_audio_buffer.committed", { item_id: "b" });
  respond("second");
  assert.equal(simulator.eventsOfType("user_speech_started").length, 2);
  assert.equal(simulator.eventsOfType("assistant_speaking").length, 2);
  assert.equal(simulator.remoteAudio.muted, false);
});

test("[realtime-simulator] old untagged audio callbacks cannot mark a new tagged reply idle", async () => {
  const { simulator, send, respond } = await playingReply();
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("input_audio_buffer.committed", { item_id: "b" });
  respond("second");
  send("output_audio_buffer.cleared");
  send("output_audio_buffer.stopped");
  simulator.remoteAudio.emit("pause");
  simulator.remoteAudio.emit("ended");
  assert.deepEqual(simulator.eventsOfType("assistant_idle").map(e => e.responseOrdinal), [1]);
  assert.equal(simulator.eventsOfType("latency_barge_in_ack").length, 0);
  send("output_audio_buffer.cleared", { response_id: "first" });
  assert.equal(simulator.eventsOfType("latency_barge_in_ack").length, 1);
  send("output_audio_buffer.stopped", { response_id: "second" });
  assert.deepEqual(simulator.eventsOfType("assistant_idle").map(e => e.responseOrdinal), [1, 2]);
});

test("[realtime-simulator] two interrupted responses keep separate acknowledgements", async () => {
  const { simulator, send, respond } = await playingReply();
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("input_audio_buffer.speech_stopped", { item_id: "b" });
  send("input_audio_buffer.committed", { item_id: "b" });
  respond("second");
  send("input_audio_buffer.speech_started", { item_id: "c" });
  send("output_audio_buffer.cleared", { response_id: "first" });
  send("response.done", { response: { id: "first", status: "cancelled" } });
  send("output_audio_buffer.cleared", { response_id: "second" });
  const starts = simulator.eventsOfType("latency_barge_in_started");
  assert.equal(starts.length, 2);
  assert.deepEqual(simulator.eventsOfType("latency_barge_in_ack").map(e => e.turnID), starts.map(e => e.turnID));
  assert.deepEqual(simulator.eventsOfType("assistant_interrupted").map(e => e.responseOrdinal), [2]);
});

test("[realtime-simulator] a duplicate clear cannot silence a second untagged response", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const send = type => simulator.providerEvent({ type });
  send("response.created");
  send("output_audio_buffer.started");
  send("input_audio_buffer.speech_started");
  send("output_audio_buffer.cleared");
  send("input_audio_buffer.committed");
  send("response.created");
  send("output_audio_buffer.started");
  send("output_audio_buffer.cleared");
  assert.deepEqual(simulator.eventsOfType("assistant_idle").map(e => e.responseOrdinal), [1]);
  send("output_audio_buffer.stopped");
  assert.deepEqual(simulator.eventsOfType("assistant_idle").map(e => e.responseOrdinal), [1, 2]);
  assert.equal(simulator.eventsOfType("latency_barge_in_ack").length, 1);
});

test("[realtime-simulator] a delayed cancellation error cannot disconnect the next reply", async () => {
  const { simulator, send, respond } = await playingReply();
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("response.done", { response: { id: "first", status: "cancelled" } });
  send("input_audio_buffer.committed", { item_id: "b" });
  respond("second");
  send("error", { error: { code: "response_cancel_not_active", message: "No active response." } });
  assert.equal(simulator.eventsOfType("transport_lost").length, 0);
  assert.deepEqual(simulator.eventsOfType("assistant_idle").map(e => e.responseOrdinal), [1]);
  send("error", { error: { code: "token_expired", message: "Credentials expired." } });
  assert.equal(simulator.eventsOfType("transport_lost")[0].credentialRefreshRecommended, true);
});

test("[realtime-simulator] a reply created during the next utterance cannot erase that input", async () => {
  const simulator = createSimulator();
  await simulator.start();
  simulator.setConnectionState("connected");
  const send = (type, fields) => simulator.providerEvent({ type, ...fields });
  send("input_audio_buffer.speech_started", { item_id: "a" });
  send("input_audio_buffer.committed", { item_id: "a" });
  send("input_audio_buffer.speech_started", { item_id: "b" });
  send("response.created", { response: { id: "first" } });
  simulator.microphoneFrame(0.2);
  simulator.microphoneFrame(0.2);
  send("input_audio_buffer.committed", { item_id: "b" });
  send("conversation.item.input_audio_transcription.completed", { item_id: "b", transcript: "New input" });
  send("response.created", { response: { id: "second" } });
  send("response.output_text.done", { response_id: "second", text: "New reply" });
  assert.deepEqual(simulator.eventsOfType("user_transcript_final").map(e => e.text), ["New input"]);
  assert.deepEqual(simulator.eventsOfType("assistant_text_final").map(e => e.text), ["New reply"]);
  assert.equal(simulator.eventsOfType("user_speech_started").length, 2);
  assert.equal(simulator.currentDataChannel.sent.filter(e => e.type === "response.cancel").length, 1);
});
